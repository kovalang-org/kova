#!/usr/bin/python3 -I
"""Install a root-owned copy outside the checkout before granting sudo access."""
import base64
import contextlib
import errno
import fcntl
import json
import locale
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import time
import uuid

BENCH = {5, 11}
REST = set(range(12)) - BENCH
FREQ = 4_000_000  # kHz; below the all-core boost clock
PROFILES = {False: (10, 200), True: (12, 100)}  # L3 ways, AMD MBA units of 1/8 GB/s
PID = re.compile(r'[2-9]|[1-9][0-9]{1,6}')
LEASE_SECONDS = 125 * 60  # just beyond the longest timing session
RECOVER = '/usr/local/sbin/kova-bench-mode off'
SYSTEM_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}
MS_UNBINDABLE = 1 << 17
HUGE_ORDER = 9  # one 2 MiB transparent huge page in 4 KiB pages
HUGE_TARGET = 512  # free 2 MiB blocks (1 GiB) compaction should leave before page cache is dropped


def require(ok, message):
    if not ok:
        raise ValueError(message)


def text(path):
    return path.read_text().strip()


def put(path, value):
    with open(path, 'w', opener=nofollow) as file:
        file.write(f'{value}\n')


def nofollow(path, flags):
    return os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)


def cpuset(value):
    cpus = set()
    for part in re.split(r'[,\s]+', value) if value else ():
        first, _, last = part.partition('-')
        cpus.update(range(int(first), int(last or first) + 1))
    return cpus


def proc(pid):
    # Ignore the free-form process name. The keys we need cannot come from it.
    status = Path(f'/proc/{pid}/status').read_bytes().partition(b'\n')[2].decode('ascii')
    return {k: v.split() for k, v in (line.split(':', 1) for line in status.splitlines() if line)}


def start_time(pid):
    return Path(f'/proc/{pid}/stat').read_bytes().rsplit(b')', 1)[1].split()[19].decode('ascii')


def live(pid, started):
    try:
        return start_time(pid) == started and proc(pid)['State'][0] not in ('Z', 'X')
    except (FileNotFoundError, ProcessLookupError):
        return False


def schema(content):
    # resctrl trims labels and values, but not domain IDs. Leave other kernel resources opaque.
    space = ' \t\r\v\f'
    require(content.endswith('\n'), 'resctrl schemata needs a final newline')
    allocations = {}
    for line in content[:-1].split('\n'):
        label, sep, values = line.partition(':')
        name = label.strip(space)
        require(sep and name and values and '\0' not in line, 'invalid line in resctrl schemata')
        if name not in ('L3', 'MB'):
            continue
        require(name not in allocations, f'duplicate {name} allocation in resctrl schemata')
        domains = allocations[name] = {}
        pattern, base = (r'[0-9a-fA-F]+', 16) if name == 'L3' else (r'[0-9]+', 10)
        for entry in values.split(';'):
            domain, sep, value = entry.partition('=')
            require(sep and re.fullmatch(r'0|[1-9][0-9]*', domain), f'invalid {name} domain ID')
            domain = int(domain)
            require(domain not in domains, f'duplicate {name} domain ID')
            value = value.strip(space)
            require(re.fullmatch(pattern, value), f'invalid {name} value in resctrl schemata')
            domains[domain] = int(value, base)
    for name in ('L3', 'MB'):
        require(name in allocations, f'no {name} allocation in resctrl schemata')
    return allocations['L3'], allocations['MB']


class Host:
    def __init__(self, fake):
        self.fake = fake is not None
        self.root = Path(fake or '/')
        self.resctrl = self.root / 'sys/fs/resctrl'
        self.cpu = self.root / 'sys/devices/system/cpu'
        self.state = self.root / 'run/kova-bench-mode'
        self.journal = self.state / 'restore.json'
        self.uid = os.geteuid()
        self.boot = text(self.root / 'proc/sys/kernel/random/boot_id')

    def trust_dir(self, path, *, missing_ok=False):
        for component in [*reversed(path.relative_to(self.root).parents), path.relative_to(self.root)]:
            directory = self.root / component
            try:
                info = directory.lstat()
            except FileNotFoundError:
                if missing_ok:
                    return
                raise
            require(stat.S_ISDIR(info.st_mode) and info.st_uid == self.uid and not info.st_mode & 0o022,
                    f'not a trusted directory: {directory}')

    def trust_file(self, fd):
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == self.uid and info.st_nlink == 1
                and not info.st_mode & 0o022, 'not a trusted regular file')
        return info

    @contextlib.contextmanager
    def locked(self):
        self.trust_dir(self.state.parent)
        self.state.mkdir(mode=0o700, exist_ok=True)
        self.trust_dir(self.state)
        require(stat.S_IMODE(self.state.stat().st_mode) == 0o700, 'state directory must be private (0700)')
        with open(self.state / 'lock', 'a', opener=nofollow) as lock:
            self.trust_file(lock.fileno())
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def load(self):
        try:
            with open(self.journal, opener=nofollow) as file:
                self.trust_file(file.fileno())
                state = json.load(file)
        except FileNotFoundError:
            return None
        require(isinstance(state, dict) and 'boot' in state, 'invalid restore journal')
        return state if state['boot'] == self.boot else None  # never replay settings across boots

    def save(self, state):
        # The directory is private; remove any unfinished temp from a killed helper.
        temp = self.journal.with_suffix('.tmp')
        temp.unlink(missing_ok=True)
        with temp.open('x') as file:
            json.dump(state, file)
            file.flush()
            os.fsync(file.fileno())
        temp.replace(self.journal)

    @staticmethod
    def run(*args):
        return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, env=SYSTEM_ENV, timeout=30).stdout.strip()

    def property(self, unit, name):
        if self.fake:
            path = self.root / 'systemd' / unit / name
            return text(path) if path.exists() else ''
        return self.run('/usr/bin/systemctl', 'show', '-P', name, '--', unit)

    def dropin(self, unit):
        path = self.root / 'run/systemd/system.control' / (unit + '.d') / '50-AllowedCPUs.conf'
        self.trust_dir(path.parent, missing_ok=True)
        return path

    def cpus(self, unit, value):
        if self.fake:
            put(self.root / 'systemd' / unit / 'AllowedCPUs', value)
            path = self.dropin(unit)
            path.parent.mkdir(parents=True, exist_ok=True)
            put(path, 'AllowedCPUs=' + value)
        else:
            self.run('/usr/bin/systemctl', 'set-property', '--runtime', '--', unit, 'AllowedCPUs=' + value)

    def slices(self):
        names = ['user.slice', 'system.slice', 'init.scope']
        if self.property('machine.slice', 'ActiveState') == 'active' or self.property('machine.slice', 'FragmentPath'):
            names.append('machine.slice')
        for unit in names:
            path = self.dropin(unit)
            old = None
            try:
                with open(path, 'rb', opener=nofollow) as file:
                    info = self.trust_file(file.fileno())
                    old = [base64.b64encode(file.read()).decode(), stat.S_IMODE(info.st_mode), info.st_gid]
            except FileNotFoundError:
                pass
            value = self.property(unit, 'AllowedCPUs')
            effective = self.property(unit, 'EffectiveCPUs')
            narrowed = (cpuset(value) if value else REST) & REST
            require(narrowed and (not effective or cpuset(effective) & narrowed), f'{unit} would have no CPUs')
            # Do not widen a prior AllowedCPUs mask or an effective mask restricted by a parent.
            if effective:
                narrowed &= cpuset(effective)
            yield unit, [value, effective, old, path.parent.exists()], narrowed

    def restore_slice(self, unit, saved):
        value, effective, old, had_dir = saved
        path = self.dropin(unit)
        self.cpus(unit, value)
        require(self.property(unit, 'AllowedCPUs') == value and
                (not effective or self.property(unit, 'EffectiveCPUs') == effective),
                f'{unit}: could not restore cpuset')
        if old is not None:
            contents, mode, gid = old
            with open(path, 'r+b', opener=nofollow) as file:
                info = self.trust_file(file.fileno())
                file.write(base64.b64decode(contents))
                file.truncate()
                if info.st_gid != gid:
                    os.fchown(file.fileno(), self.uid, gid)
                os.fchmod(file.fileno(), mode)
        else:
            path.unlink(missing_ok=True)
            if not had_dir and path.parent.is_dir() and not any(path.parent.iterdir()):
                path.parent.rmdir()

    def start_scope(self, scope, pidfd, uid):
        # A pidfd keeps systemd from attaching a reused PID. The scope is beside
        # user.slice, not below it, and only the verified worker enters it.
        import dbus
        bus = dbus.bus.BusConnection('unix:path=/run/dbus/system_bus_socket')
        manager = dbus.Interface(bus.get_object('org.freedesktop.systemd1', '/org/freedesktop/systemd1'),
                                 'org.freedesktop.systemd1.Manager')
        manager.StartTransientUnit(scope, 'fail', [
            ('Slice', dbus.String('-.slice')),
            ('PIDFDs', dbus.Array([dbus.types.UnixFd(pidfd)], signature='h')),
            ('AllowedCPUs', dbus.ByteArray(b'\x20')),  # CPU 5
            ('User', dbus.String(uid)),
            ('DelegateControllers', dbus.Array(['memory'], signature='s')),
            ('MemoryMax', dbus.UInt64(24 << 30)),
            ('RuntimeMaxUSec', dbus.UInt64(LEASE_SECONDS * 1_000_000)),
            ('TimeoutStopUSec', dbus.UInt64(3_000_000)),
            ('CollectMode', dbus.String('inactive-or-failed')),
        ], [], timeout=20)
        self.run('/usr/bin/systemctl', 'start', '--', scope)  # wait for the start job
        require(self.property(scope, 'EffectiveCPUs') == '5' and self.property(scope, 'ActiveState') == 'active',
                'timing worker did not enter a scope restricted to CPU 5')

    def stop_scope(self, scope):
        if self.fake or self.property(scope, 'LoadState') == 'not-found':
            return
        try:
            self.run('/usr/bin/systemctl', 'stop', '--', scope)
        except subprocess.CalledProcessError:
            # An exited worker's scope can be collected between show and stop.
            if self.property(scope, 'LoadState') != 'not-found':
                raise

    def mount_info(self):
        self.trust_dir(self.resctrl)
        if self.fake:
            source = text(self.resctrl / '.mount')
            return ['fake', 'resctrl', source, 'rw'] if source else None
        mounts = []
        for line in Path('/proc/self/mountinfo').read_text().splitlines():
            left, _, right = line.partition(' - ')
            mid, _, dev, root, target, *_ = left.split()
            kind, source, options = right.split()
            if target == str(self.resctrl):
                require(root == '/', 'resctrl mount must not be a mounted subtree')
                mounts.append([mid + ':' + dev, kind, source, options])
            elif kind == 'resctrl':
                raise ValueError('resctrl already mounted elsewhere')
        require(len(mounts) <= 1, 'stacked mounts at resctrl')
        return mounts[0] if mounts else None

    def mount(self, source):
        if self.fake:
            put(self.resctrl / '.mount', source or '')
        elif source:
            self.mount_syscall('resctrl mount', source.encode('ascii'), b'resctrl', 0)
        else:
            self.run('/usr/bin/umount', '-i', '-n', '--', str(self.resctrl))

    def mount_syscall(self, what, source, kind, flags):
        # Use the syscall errno, not mount(8)'s generic failure exit code.
        from ctypes import CDLL, c_ulong, get_errno
        mount = CDLL(None, use_errno=True).mount
        if mount(source, os.fsencode(self.resctrl), kind, c_ulong(flags), None) == -1:
            error = get_errno()
            raise OSError(error, f'{what}: {os.strerror(error)}', self.resctrl)

    def unbindable(self):
        # resctrl has one superblock, and any copy of our mount keeps it alive. systemd's PrivateNetwork=
        # gives a service a fresh sysfs and bind-mounts the host's /sys submounts onto it; that copy is
        # not a propagation peer of ours, so our unmount leaves it and the next mount fails with EBUSY
        # until the service exits. Unbindable mounts are skipped by recursive binds and refused by
        # single ones; a namespace's plain copy under its slave /sys still goes with our unmount. A
        # namespace unshared with private propagation keeps its copy; busy_error names such a holder.
        if not self.fake:
            self.mount_syscall('resctrl unbindable', None, None, MS_UNBINDABLE)

    def resctrl_holders(self):
        # Name one process per other mount namespace that still has a resctrl mount. Everything read
        # here is untrusted: names are escaped, and a unit is named only from systemd's own cgroup levels.
        def name(value):
            return value if re.fullmatch(r'[\w@.:+-]{1,80}', value, re.ASCII) else ascii(value[:80])

        proc = self.root / 'proc'
        holders, namespaces = [], {os.readlink(proc / 'self/ns/mnt')}
        for pid in sorted(int(p.name) for p in proc.iterdir() if p.name.isdecimal()):
            try:
                path = proc / str(pid)
                sources = [fs.split()[1] for line in (path / 'mountinfo').read_text().splitlines()
                           if (fs := line.partition(' - ')[2]).startswith('resctrl ')]
                if not sources:
                    continue
                namespace = os.readlink(path / 'ns/mnt')
                if namespace in namespaces:
                    continue
                cgroup = text(path / 'cgroup').partition('0::')[2]
                comm = text(path / 'comm')
            except (OSError, IndexError, UnicodeDecodeError):
                continue  # exited, or not readable
            namespaces.add(namespace)
            # /system.slice/[NAME.slice/...]UNIT.service[/subgroups a delegated service made]
            levels = cgroup.split('/')[1:]
            unit = next((level for level in levels[1:] if not level.endswith('.slice')), '') \
                if levels[:1] == ['system.slice'] else ''
            unit = name(unit) if unit.endswith('.service') else None
            holders.append((unit, f'{unit or name(comm)} (pid {pid}, source {name(sources[0])})'))
        return holders

    def busy_error(self, error):
        try:
            holders = self.resctrl_holders()
        except OSError:
            holders = None
        if not holders:
            return error
        units = [unit for unit, _ in holders if unit]
        fix = (f'stop {"it" if len(units) == 1 else "them"} with sudo systemctl stop {" ".join(units)} (a socket- '
               'or D-Bus-activated service starts again on demand, without the copy)' if len(units) == len(holders) else
               'end the holder' + 's' * (len(holders) > 1))
        held = ', '.join(holder for _, holder in holders[:4]) + (', ...' if len(holders) > 4 else '')
        return OSError(error.errno, f'{error.strerror}: resctrl is still mounted in another mount namespace, '
                       f'held by {held}; {fix} and retry, or time with KOVA_BENCH_MODE=0')

    def mount_new(self, state):
        # Under the journal lock, record the source tag before mount(2) so
        # recovery can identify our mount even if we die at the syscall.
        source = state['mount_source'] = 'kova-bench-' + state['id']
        self.save(state)
        deadline = time.monotonic() + 1
        failed = False
        try:
            while True:
                failed = False
                try:
                    self.mount(source)
                    return
                except OSError as e:
                    # A signal can raise InterruptedError without an errno
                    # after mount(2) succeeded. Leave that case to recovery.
                    failed = e.errno is not None
                    if e.errno != errno.EBUSY:
                        raise
                    remaining = deadline - time.monotonic()
                    if remaining > 0:
                        time.sleep(min(0.05, remaining))
                        if self.mount_info() is not None:
                            raise
                        if time.monotonic() < deadline:
                            continue
                    # Nothing is mounted here, so another namespace may hold the superblock.
                    raise self.busy_error(e) from None
        finally:
            # A confirmed failure leaves no host changes to roll back, even
            # if a concurrent mount now makes mount_info() refuse inspection.
            if failed:
                self.journal.unlink(missing_ok=True)

    def resctrl_tenants(self, group):
        r = self.resctrl
        return any(p.is_dir() and p.name not in ('info', 'mon_data', 'mon_groups', group) for p in r.iterdir()) or any(
            (r / 'mon_groups').glob('*'))

    def read_resctrl(self, path, limit):
        self.trust_dir(path.parent)
        with open(path, 'rb', opener=nofollow) as file:
            self.trust_file(file.fileno())
            return file.read(limit)

    def resctrl_text(self, path):
        limit = 4096
        data = self.read_resctrl(path, limit + 1)
        require(len(data) <= limit, f'resctrl {path.name} is too large')
        return data.decode('ascii')  # no newline translation of saved schemata

    def resctrl_error(self, message, schemata=None):
        # Best effort, behind the verified mount gate. Bound both the reads and the escaped output.
        per_file, total = 512, 4096

        def preview(value):
            return ascii(value[:per_file]) + ('...' if len(value) > per_file else '')

        def evidence_file(path):
            return self.read_resctrl(path, per_file + 1).decode('ascii', 'replace')

        if schemata is None:
            with contextlib.suppress(OSError, ValueError):
                schemata = evidence_file(self.resctrl / 'schemata')
        evidence = ['schemata=' + ('unavailable' if schemata is None else preview(schemata))]
        info = self.resctrl / 'info'
        with contextlib.suppress(OSError, ValueError):
            self.trust_dir(info)
            dirs, suffix = [], ''
            with os.scandir(info) as entries:
                for i, entry in enumerate(entries):
                    if i == 16:
                        suffix = '...'
                        break
                    if entry.is_dir(follow_symlinks=False):
                        dirs.append(entry.name)
            evidence.append(f'info/ directories={ascii(sorted(dirs))}{suffix}')
        for name in ('L3/cbm_mask', 'L3/min_cbm_bits', 'L3/num_closids',
                     'MB/bandwidth_gran', 'MB/min_bandwidth', 'MB/delay_linear'):
            with contextlib.suppress(OSError, ValueError):
                value = evidence_file(info / name)
                if len(value) <= per_file:
                    value = value.strip()
                evidence.append(f'info/{name}={preview(value)}')
        report = ascii(message[:per_file])[1:-1] + '; ' + ', '.join(evidence)
        return ValueError(report if len(report) <= total else report[:total - 3] + '...')

    def resctrl_split(self, original, tight):
        r = self.resctrl
        domain = int(text(self.cpu / 'cpu5/cache/index3/id'))
        l3, mb = schema(original)
        full = int(self.resctrl_text(r / 'info/L3/cbm_mask'), 16)
        ways, cap = PROFILES[tight]
        require(l3.keys() == mb.keys() == {domain} and full == 0xffff and
                int(self.resctrl_text(r / 'info/L3/min_cbm_bits')) <= 16 - ways, 'need one 16-way L3 with CAT and MBA')
        require(l3[domain] <= full, 'L3 mask exceeds the supported cache ways')
        if not self.fake:
            require('AuthenticAMD' in Path('/proc/cpuinfo').read_text(), 'need AMD hardware MBA')
        original_mb = mb[domain]
        require(original_mb <= 0xffffffff, 'MB value exceeds the kernel limit')
        require(cap < original_mb, 'the default group already has a tight bandwidth limit')
        rest = (1 << (16 - ways)) - 1
        return domain, f'{full ^ rest:x}', f'{rest:04x}', original_mb, cap

    def set_schema(self, group, domain, mask, bandwidth):
        put(group / 'schemata', f'L3:{domain}={mask}\nMB:{domain}={bandwidth}')
        got = None
        try:
            got = self.resctrl_text(group / 'schemata')
            l3, mb = schema(got)
            require(l3 == {domain: int(mask, 16)} and mb == {domain: bandwidth},
                    'resctrl did not apply the requested split')
        except (OSError, ValueError) as e:
            raise self.resctrl_error(f'{group.name}: {e}', got) from e

    def policy(self, cpu):
        path = self.cpu / f'cpu{cpu}/cpufreq'
        if not self.fake:
            path = path.resolve(strict=True)  # sysfs's kernel-created policy link
            require(path.parent == self.cpu / 'cpufreq' and re.fullmatch(r'policy[0-9]+', path.name),
                    f'unexpected cpufreq policy for CPU {cpu}')
        self.trust_dir(path)
        require({cpu} <= set(map(int, text(path / 'related_cpus').split())) <= BENCH,
                f'CPU {cpu} has a policy shared with a non-timing CPU')
        return path

    def clock(self, cpu, low, high, *, min_first):
        path = self.policy(int(cpu))
        minimum, maximum = [path / ('scaling_' + bound + '_freq') for bound in ('min', 'max')]
        changes = [(minimum, low), (maximum, high)]
        # Order against requests, not lagging readback: each bound can be original or FREQ during rollback.
        if not min_first:
            changes.reverse()
        for file, value in changes:
            # Reassert even a matching limit: rollback may see it while a bench request is still queued.
            put(file, value)
            # The kernel updates the effective policy limits from the QoS requests asynchronously.
            deadline = time.monotonic() + 1
            while int(text(file)) != value:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ValueError(f'{file.name} did not settle at {value} kHz on CPU {cpu}')
                time.sleep(min(0.01, remaining))

    def activate(self, state, pidfd, uid, tight):
        self.trust_dir(self.cpu)
        require(text(self.cpu / 'online') == '0-11' and
                cpuset(text(self.cpu / 'cpu5/topology/thread_siblings_list')) == BENCH,
                'need CPUs 0–11 with 5 and 11 as siblings')
        clocks = {}
        for cpu in sorted(BENCH):
            path = self.policy(cpu)
            require(int(text(path / 'cpuinfo_min_freq')) <= FREQ <= int(text(path / 'cpuinfo_max_freq')),
                    f'CPU {cpu} does not support {FREQ} kHz')
            clocks[str(cpu)] = [int(text(path / ('scaling_' + bound + '_freq'))) for bound in ('min', 'max')]
        slices = list(self.slices())
        mount = self.mount_info()
        if mount is None:
            self.mount_new(state)
            mount = self.mount_info()
            require(mount and mount[2] == state['mount_source'], 'could not identify new resctrl mount')
            self.unbindable()
        require(mount[1] == 'resctrl', 'need resctrl with hardware MBA')
        if 'mba_MBps' in mount[3].split(','):
            raise self.resctrl_error(f'need resctrl with hardware MBA; mount options={mount[3]!r}')
        group = 'kova-bench-' + state['id']
        require(not self.resctrl_tenants(None), 'resctrl already has allocation or monitoring groups')
        original = None
        try:
            original = self.resctrl_text(self.resctrl / 'schemata')
            domain, bench_mask, rest_mask, original_mb, cap = self.resctrl_split(original, tight)
        except (OSError, ValueError) as e:
            raise self.resctrl_error(str(e), original) from e
        state.update(mount=mount, schemata=original, group=group)
        self.save(state)
        group = self.resctrl / group
        group.mkdir()
        self.set_schema(self.resctrl, domain, rest_mask, cap)
        self.set_schema(group, domain, bench_mask, original_mb)
        put(group / 'cpus_list', '5,11')
        require(cpuset(text(group / 'cpus_list')) == BENCH, 'resctrl did not assign the timing CPUs')
        if not self.fake:
            state['scope'] = group.name + '.scope'
            self.save(state)
            self.start_scope(state['scope'], pidfd, uid)
        state['slices'] = {}
        for unit, saved, narrowed in slices:
            state['slices'][unit] = saved
            self.save(state)
            self.cpus(unit, ','.join(map(str, sorted(narrowed))))
            if saved[1]:
                require(cpuset(self.property(unit, 'EffectiveCPUs')) == narrowed, f'{unit} did not apply its cpuset')
        state['clocks'] = clocks
        self.save(state)
        for cpu, (low, _) in clocks.items():
            self.clock(cpu, FREQ, FREQ, min_first=FREQ < low)
        state['ready'] = True
        self.save(state)

    def free_huge(self):
        # buddyinfo lines: "Node 0, zone Normal" and then free block counts by order.
        return sum(int(n) << (order - HUGE_ORDER)
                   for line in (self.root / 'proc/buddyinfo').read_text().splitlines()
                   for order, n in enumerate(line.split()[4:]) if order >= HUGE_ORDER)

    def compact(self):
        # A huge-page fault that finds no free 2 MiB block stalls in direct compaction, which the timed
        # program pays as system time. Compacting and dropping clean page cache change no setting, so
        # there is nothing to journal or restore. Dirty pages, slab and anonymous memory are kept.
        vm = self.root / 'proc/sys/vm'
        put(vm / 'compact_memory', 1)
        if self.free_huge() < HUGE_TARGET:
            put(vm / 'drop_caches', 1)
            put(vm / 'compact_memory', 1)

    def restore_resctrl(self, state):
        mount = self.mount_info()
        source = state.get('mount_source')
        ours = source and mount and mount[1:3] == ['resctrl', source]
        if source and not ours:
            return  # our mount is gone; do not touch a replacement
        failure = None
        if 'schemata' in state:
            require(mount == state['mount'], 'the original resctrl mount is no longer available')
            # Reset the allocation even if an open file prevents unmounting.
            try:
                group = self.resctrl / state['group']
                if group.exists():
                    self.trust_dir(group)
                    if self.fake:
                        for path in group.iterdir():
                            path.unlink()
                    group.rmdir()
                path = self.resctrl / 'schemata'
                with open(path, 'w', opener=nofollow) as file:
                    file.write(state['schemata'])
                # The kernel accepts padded labels and prints them with the original alignment.
                require(self.resctrl_text(path) == state['schemata'], 'resctrl did not restore the original schemata')
            except (OSError, ValueError) as e:
                failure = e
        if ours:
            require(not self.resctrl_tenants(state.get('group')), 'new resctrl groups exist; not unmounting')
            if not self.fake or failure is None:
                self.mount(None)  # a successful real unmount also resets the allocation
                return
        if failure is not None:
            raise failure

    def restore(self, state):
        errors = []

        def attempt(fn, *args, **kwargs):
            try:
                fn(*args, **kwargs)
            except Exception as e:
                errors.append(f'{fn.__name__}: {e}')

        state['ready'] = False
        with contextlib.suppress(OSError):
            self.save(state)  # proceed even if unable to update the journal
        if state.get('scope'):
            attempt(self.stop_scope, state['scope'])
        for cpu, (low, high) in state.get('clocks', {}).items():
            attempt(self.clock, cpu, low, high, min_first=high < FREQ)
        for unit, saved in state.get('slices', {}).items():
            attempt(self.restore_slice, unit, saved)
        if 'schemata' in state or 'mount_source' in state:
            attempt(self.restore_resctrl, state)
        require(not errors, 'could not restore all settings; retry off:\n' + '\n'.join(errors))
        self.journal.unlink(missing_ok=True)


@contextlib.contextmanager
def worker(pid, uid):
    require(uid and uid.isascii() and uid.isdecimal() and int(uid) != 0, 'need an identified unprivileged sudo caller')
    with contextlib.ExitStack() as stack:
        pidfd = os.pidfd_open(pid)
        stack.callback(os.close, pidfd)
        p = proc(pid)
        require(p['Uid'] == [uid] * 4 and p['NoNewPrivs'] == ['1'] and int(p['CapPrm'][0], 16) == 0,
                'worker must be unprivileged and owned by the caller')
        # Scope attachment moves the thread group, not just its leader. Reject
        # multithreaded workers: no unchecked thread may bring other credentials.
        require(p['Threads'] == ['1'], 'need a single-threaded worker')
        parent = int(p['PPid'][0])
        require(parent > 1, 'worker must have a live supervisor')
        ownerfd = os.pidfd_open(parent)
        stack.callback(os.close, ownerfd)
        # The worker must belong to the invocation's own supervisor. Walk past
        # sudo and its optional PTY monitor; never accept an unrelated PID.
        caller = os.getppid()
        for _ in range(8):
            if caller == parent or caller <= 1:
                break
            caller = int(proc(caller)['PPid'][0])
        require(caller == parent and proc(parent)['Uid'] == [uid] * 4 and int(proc(pid)['PPid'][0]) == parent,
                'worker must be a child of the invoking supervisor')
        poll = select.poll()
        for fd in (pidfd, ownerfd):
            poll.register(fd, select.POLLIN)
        require(not poll.poll(0), 'worker or supervisor already exited')
        yield pidfd, poll


def interrupted(signum, _frame):
    # A second signal must not interrupt rollback.
    ignore_signals()
    raise InterruptedError(f'caught signal {signum}')


def ignore_signals(handler=signal.SIG_IGN):
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, handler)


def lease(host, pid, uid, tight):
    # Do not mutate anything until the caller can distinguish this helper from
    # a sudo refusal. A second on must not share or tear down the active lease.
    print('accepted', flush=True)
    with worker(pid, uid) as (pidfd, poll):
        state = {'boot': host.boot, 'id': uuid.uuid4().hex, 'lease': [os.getpid(), start_time(os.getpid())]}
        ignore_signals(interrupted)
        try:
            with host.locked():
                require(host.load() is None, f'bench mode already has a session or stale state; recover with {RECOVER}')
                # Only after the check above: never compact under another lease's timing.
                host.compact()
                host.activate(state, pidfd, uid, tight)
                require(not poll.poll(0), 'worker or supervisor exited during activation')
                print('ready ' + state.get('scope', '-'), flush=True)
            # Worker exit, supervisor exit/SIGKILL, and the absolute wall cap
            # all end the lease, even if nobody calls off.
            poll.poll(LEASE_SECONDS * 1000)
        finally:
            ignore_signals()
            with host.locked():
                saved = host.load()
                if saved and saved['id'] == state['id']:
                    host.restore(saved)


def main():
    args = sys.argv[1:]
    on = (len(args) in (2, 3) and args[0] == 'on' and PID.fullmatch(args[1]) and
          (len(args) == 2 or args[2] == 'tight'))
    if not on and args not in (['off'], ['status']):
        print('usage: bench-mode.sh {on WORKER_PID [tight]|off|status}', file=sys.stderr)
        return 2
    if os.geteuid() == 0:
        # sudo supplies the only caller input other than argv. Never inspect a
        # test root, a working directory, Python hooks, or a caller's D-Bus env.
        uid, fake = os.environ.get('SUDO_UID'), None
        os.environ.clear()
        os.environ.update(SYSTEM_ENV)
        locale.setlocale(locale.LC_ALL, 'C')
        os.chdir('/')
    else:
        uid, fake = str(os.geteuid()), os.environ.get('KOVA_BENCH_ROOT')
        require(fake and Path(fake).is_absolute() and Path(fake).is_dir(), 'root required (or set a test KOVA_BENCH_ROOT)')
    os.umask(0o077)
    host = Host(fake)
    if on:
        lease(host, int(args[1]), uid, len(args) == 3)
    else:
        ignore_signals()
        with host.locked():
            state = host.load()
            if args == ['status']:
                status = 'off' if state is None else 'on' if state.get('ready') and live(*state['lease']) else 'stale'
                print('lease-v1', status)
            elif state is not None:
                host.restore(state)
            else:
                host.journal.unlink(missing_ok=True)
    return 0


try:
    sys.exit(main())
except Exception as e:
    print(f'bench-mode: {e}', file=sys.stderr)
    if os.geteuid() == 0 and sys.argv[1:] == ['status']:
        # Distinguish a broken journal from sudo not authorizing the helper.
        print('lease-v1 unknown')
        sys.exit(0)
    sys.exit(1)
