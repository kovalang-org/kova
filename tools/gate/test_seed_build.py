"""Exercise the seed route and its publication protocol without real compilers."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from unittest.mock import patch

import batch
import verify_switch
import build_android
import build_darwin
import native_assets
import seed_build
import std_objects
from bootstrap import function_order, release_seed, seed


class ReleaseBuild(unittest.TestCase):
    def test_linked_id_requires_one_filled_slot_bound_to_the_binary(self):
        binary = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'kova'
        tag = b'Kova:compiler:v1Kova:content-id:'
        empty = tag + bytes(64) + b'code'
        identity = hashlib.sha256(b'Kova linked compiler v1' + empty).digest()
        valid = tag + identity * 2 + b'code'
        binary.write_bytes(valid)
        self.assertEqual(release_seed.linked_id(binary, 'linux-x86_64'), identity.hex())
        for invalid in (b'code', empty, valid[:-1], tag + identity + bytes(32) + b'code',
                        valid.ljust(4096, b'\0') + valid):
            binary.write_bytes(invalid)
            with self.assertRaisesRegex(ValueError, 'compiler ID'):
                release_seed.linked_id(binary, 'linux-x86_64')

    def test_mac_smoke_rejects_a_swapped_compiler_before_execution(self):
        from release import macos
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        binary = root / 'kova'
        binary.write_bytes(b'release C')
        expected = seed.digest(binary)
        binary.write_bytes(b'another compiler')
        archive = root / 'release.tar.gz'
        with tarfile.open(archive, 'w:gz') as tar:
            tar.add(binary, f'{macos.TOP}/kova')
        with self.assertRaisesRegex(ValueError, 'differs from release C'):
            macos.smoke(archive, '0.1.0', 'a' * 40, expected)

    def test_mac_id_needs_both_copies_and_the_final_signature(self):
        binary = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'kova'
        tag = b'Kova:compiler:v1Kova:content-id:'
        identity = b'x' * 32
        with patch.object(subprocess, 'run') as verify:
            for bad in (bytes(64), identity + bytes(32), identity):
                binary.write_bytes(tag + bad)
                with self.assertRaisesRegex(ValueError, 'compiler ID'):
                    release_seed.linked_id(binary, release_seed.MAC)
            verify.assert_not_called()
            binary.write_bytes(tag + identity * 2)
            self.assertEqual(release_seed.linked_id(binary, release_seed.MAC), identity.hex())
            verify.assert_called_once_with(['/usr/bin/codesign', '--verify', '--strict', '-R=identifier kova', binary],
                                           check=True)

    def test_checked_chain_and_product_comparisons(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        bridge, fmt = root / 'bridge', root / 'old-format'
        # The pin emitted different bytes before a code generation change.
        bridge.write_text('old dev kova')
        fmt.write_text('old dev kova_format')
        drivers = {'A': bridge, 'B': root / 'A', 'C': root / 'B',
                   'release-format': root / 'B', 'rebuilt-format': root / 'C',
                   'bridge-development': bridge, 'bridge-format': bridge,
                   'candidate-development': root / 'C', 'candidate-format': root / 'C'}

        def build(name, driver, *, release=False, command='kova'):
            self.assertEqual(driver, drivers[name])
            self.assertEqual(release, not name.startswith(('bridge-', 'candidate-')))
            self.assertEqual(command, 'kova_format' if name.endswith('-format') else 'kova')
            product = root / name
            mode = 'release ' if release and command != mismatch else 'dev '
            if name == 'A' and mismatch == 'dev A':
                mode = 'dev '
            if release and mismatch == 'old ' + ('A' if name == 'A' else command):
                mode = 'old dev '
            if release and command == 'kova' and recorded:
                mode += 'ordered '
            product.write_text('changed' if name == mismatch else mode + command)
            return product

        def record(compiler, name='order'):
            self.assertEqual(compiler, root / 'A')
            recorded.append(name)
            return 'same'

        mismatch = None
        recorded = []
        self.assertEqual(release_seed.qualify(build, bridge, fmt, None), root / 'C')
        self.assertEqual(release_seed.qualify(build, bridge, fmt, record), root / 'C')
        self.assertEqual(recorded, ['order', 'order-again'])
        recorded = []
        with self.assertRaisesRegex(ValueError, 'the function order changed nothing'):
            release_seed.qualify(build, bridge, fmt, lambda *_: None)
        with self.assertRaisesRegex(ValueError, 'two recordings of the function order differ'):
            release_seed.qualify(build, bridge, fmt, lambda _, name='order': recorded.append(name) or name)
        recorded = []
        for mismatch, error in [('C', 'release fixpoint mismatch'),
                                ('rebuilt-format', 'release formatter mismatch'),
                                ('bridge-development', 'development compiler mismatch'),
                                ('candidate-development', 'development compiler mismatch'),
                                ('bridge-format', 'development formatter mismatch'),
                                ('candidate-format', 'development formatter mismatch'),
                                ('old A', 'release A matches development bridge'),
                                ('dev A', 'release A matches development compiler'),
                                ('old kova', 'release product matches development bridge'),
                                ('old kova_format', 'release formatter matches development formatter'),
                                ('kova', 'release compiler matches development compiler'),
                                ('kova_format', 'release formatter matches development formatter')]:
            with self.subTest(mismatch=mismatch), self.assertRaisesRegex(ValueError, error):
                release_seed.qualify(build, bridge, fmt, None)

    def test_a_release_must_not_lose_its_profile(self):
        profile = b'kova count profile 2\n' + b''.join(f'f{i}\t1\t0:1\n'.encode() for i in range(100))
        profile += b'g\t-\t-\t1\t0:f0\n'
        laid = ('note: layout profile: {} of 100 functions still have the blocks it lists; 1 plan-only rows; '
                '1 of 1 callers matched; 1 of 1 sites spliced')
        release_seed.require_coverage(release_seed.laid_out(laid.format(90), profile))
        with self.assertRaisesRegex(ValueError, 'more profile matches'):
            release_seed.require_coverage(release_seed.laid_out(laid.format(101), profile))
        for matched in [0, 89]:
            with self.assertRaisesRegex(ValueError, 'below 90%'):
                release_seed.require_coverage(release_seed.laid_out(laid.format(matched), profile))
        for extra in [b'bad\t1\t0:0\n', b'f0\t1\t0:1\n']:
            with self.assertRaisesRegex(ValueError, 'malformed or duplicate'):
                release_seed.require_coverage(release_seed.laid_out(laid.format(100), profile + extra))
        coverage = release_seed.laid_out(laid.format(100), profile)
        release_seed.require_coverage(dict(coverage, replayed=8, callers=10))
        for replayed, callers in [(0, 0), (3, 159), (79, 100), (11, 10)]:
            with self.assertRaisesRegex(ValueError, 'callers'):
                release_seed.require_coverage(dict(coverage, replayed=replayed, callers=callers))
        with self.assertRaisesRegex(ValueError, 'planned sites'):
            release_seed.require_coverage(dict(coverage, spliced=0))
        with self.assertRaisesRegex(ValueError, 'took no layout from tools/bootstrap/layout.profile'):
            release_seed.laid_out('note: `layout.profile` holds no layout profile; building without one\n', profile)

    def test_function_order_needs_the_whole_hash_seed(self):
        code = '10 T kova_start\n20 4 t std::Map.get\n30 4 t core_key.equal\n40 4 t main::main\n'
        seed_, keys = '50 8 B kova_hash_seed\n', '60 20 b kova_hash_keys\n'
        split = ''.join(f'{0x60 + 8 * i:x} 8 b kova_hash_keys.{i}\n' for i in range(4))
        for data, places in [(seed_ + keys, 2), (seed_ + split, 5)]:
            with patch.object(function_order.subprocess, 'check_output', return_value=code + data):
                rows, hashes = function_order.functions('kova')
            self.assertEqual(list(rows), [0x20, 0x30, 0x40])
            self.assertEqual(len(hashes), places)
        for data in ('', seed_, keys):
            with (patch.object(function_order.subprocess, 'check_output', return_value=code + data),
                  self.assertRaisesRegex(ValueError, 'no hash seed')):
                function_order.functions('kova')

    @unittest.skipUnless(sys.platform == 'linux' and platform.machine() in function_order.MACHINES, 'needs ptrace')
    def test_function_order_leaves_a_traced_tool_to_the_compiler(self):
        # As src/host/os/linux does: a tool stopped before its exec, which another thread then traces.
        source = r'''
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <unistd.h>
unsigned long seed;
static _Atomic pid_t tool;
static _Alignas(16) char stack[65536];
__attribute__((noinline)) void entered(void) { __asm__(""); }
__attribute__((noinline)) void child_only(void) { __asm__(""); }
static int launch(void *unused) {
    tool = getpid();
    kill(tool, SIGSTOP);
    execl("/bin/true", "true", (char *)0);
    return 1;
}
static void *watch(void *failed) {
    siginfo_t stop;
    while (tool == 0) sched_yield();
    *(long *)failed = waitid(P_PID, tool, &stop, WSTOPPED | WNOWAIT) || ptrace(PTRACE_SEIZE, tool, 0, 0);
    kill(tool, SIGCONT);
    return 0;
}
int main(void) {
    pthread_t thread;
    long failed = 0;
    seed = 1;
    entered();
    pid_t child = fork();
    if (!child) { alarm(10); child_only(); _exit(0); }
    int status;
    if (child < 0 || waitpid(child, &status, 0) != child || status) return 2;
    if (pthread_create(&thread, 0, watch, &failed)) return 3;
    if (clone(launch, stack + sizeof stack, CLONE_VM | CLONE_VFORK | SIGCHLD, 0) < 0) return 4;
    pthread_join(thread, 0);
    return waitpid(tool, &status, 0) != tool || status || failed;
}
'''
        work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        subprocess.run(['cc', '-O1', '-fPIE', '-pie', '-pthread', '-x', 'c', '-', '-o', work / 'kova'],
                       input=source, text=True, check=True)
        names = subprocess.check_output(['nm', work / 'kova'], text=True).splitlines()
        at = {name: int(address, 16) for address, _, name in (line.split() for line in names if line[0] != ' ')}
        # The child's initial stop can come before the parent's fork event. Keep that event out of the
        # recorder altogether: the child must be safe to run even if the parent hasn't reported it yet.
        waitpid = os.waitpid

        def child_first(pid, flags):
            task, state = waitpid(pid, flags)
            if state >> 16 == function_order.FORK:
                function_order.ptrace(function_order.CONT, task)
                return waitpid(pid, flags)
            return task, state

        rows = {at[name]: name for name in ('entered', 'child_only')}
        with patch.object(os, 'waitpid', child_first):
            hit = function_order.run(work / 'kova', [], rows, [(at['seed'], 8)], work, {})
        self.assertEqual(hit, {at['entered']})

        # A failed detach leaves both processes stopped. A retry must not inherit either one.
        ptrace = function_order.ptrace
        stopped = []

        def fail(request, pid, *args, **kwargs):
            if request == function_order.SETOPTIONS:
                stopped.append(pid)
            if request == function_order.DETACH:
                stopped.append(pid)
                raise ValueError('trace failed')
            return ptrace(request, pid, *args, **kwargs)

        with patch.object(function_order, 'ptrace', fail), self.assertRaisesRegex(ValueError, 'trace failed'):
            function_order.run(work / 'kova', [], rows, [(at['seed'], 8)], work, {})
        for pid in stopped:
            with self.assertRaises(ChildProcessError):
                os.waitpid(pid, os.WNOHANG)
        self.assertFalse(any(fd.readlink() == Path(f'/proc/{stopped[0]}/mem')
                             for fd in Path('/proc/self/fd').iterdir() if fd.is_symlink()))


class NativeBuild(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        (self.root / 'kova.toml').write_text('name = "example"')
        for name in ('lib/std/main.kova', 'lib/runtime/object.c', 'docs/guide.md'):
            path = self.root / name
            path.parent.mkdir(parents=True)
            path.write_text('original')
        (self.root / 'vendor').symlink_to(verify_switch.ROOT / 'vendor')
        self.input = self.root / 'src/local.kova'
        self.input.parent.mkdir(parents=True)
        self.input.write_text('original')
        self.builder = self.root / 'builder'
        (self.builder / seed.MUSL).mkdir(parents=True)
        (self.builder / 'bin/kova').write_text('builder')
        self.index = self.builder / seed.MUSL / 'runtime-dev.idx'
        self.index.write_bytes(b'KOVARIX\x03' + bytes(32))
        manifest = self.builder / 'manifest.json'
        host = {'os': 'Linux', 'arch': 'x86_64'}
        manifest.write_text(json.dumps(dict(files=seed.inventory(self.builder), runtime_id='00' * 32,
                                            host=dict(host, minimum_glibc='2.34'))))
        self.store = self.root / 'store'
        self.enterContext(patch.object(seed_build, 'STORE', self.store))
        self.pin = seed.digest(manifest)
        self.enterContext(patch.dict(seed_build.PUBLIC, {
            target: seed_build.PublicSeed('source', self.pin, 'archive') for target in seed_build.PUBLIC}))
        self.enterContext(patch.object(seed_build, 'location', return_value=self.builder))
        self.enterContext(patch.object(seed_build.baseline, 'tool_files', return_value='sdk'))
        self.enterContext(patch.object(seed, 'host', return_value=host))
        self.enterContext(patch.object(verify_switch, 'SHARED_HOST', False))
        self.enterContext(patch.object(verify_switch, 'run', self.run_command))
        (self.root / 'ld').symlink_to('/bin/sh')
        self.enterContext(patch.dict(os.environ, KOVA_SELFHOST_CHECKER='', KOVA_TOOL_LINKER_DIR=str(self.root)))
        self.enterContext(patch.object(verify_switch, 'native_assets', wraps=native_assets)).install = self.install
        self.drivers = []
        self.build_envs = []
        self.product = 'A'
        self.deterministic = True

    def test_arm_reader_is_independent_of_seed_and_local_prefix(self):
        for host in ('linux-arm64', 'macos-arm64'):
            reader = self.root / 'vendor/cread' / host
            cread = release_seed.cread
            expected = {'CC': f'cc -L{reader}', 'CPATH': str(reader)}
            self.assertEqual(cread.release_env(self.root, host), expected)
            self.assertEqual(cread.compiler_env(self.root, host, self.builder), expected)
            metadata = seed_build.inputs(self.root, self.builder, 'development', self.pin, reader_host=host)
            self.assertEqual(metadata['reader'], seed_build.sources(reader))
            self.assertNotEqual(metadata['reader'], seed_build.inputs(self.root, self.builder, 'development', self.pin)['reader'])

    def reference_assets(self, reference):
        # The recording compiler need not supply any Darwin inputs.
        (reference / seed.MUSL).mkdir(parents=True, exist_ok=True)
        (reference / seed.MUSL / 'runtime-dev.idx').write_bytes(b'KOVARIX\x03' + b'x' * 32)
        self.assets(reference / seed.ASSETS)
        (reference / seed.ASSETS / 'std-prefix.image').write_text('wrong producer')

    def run_command(self, cwd, *args, **options):
        if args[-1] == 'darwin':
            writer, dest, stamp, _ = args
            self.assertEqual(writer.name, 'runtime_index')
            for mode in ('dev', 'release'):
                output = dest / 'kova-runtime/aarch64-macos' / f'runtime-{mode}.idx'
                output.write_bytes(b'KOVARIX\x03' + bytes.fromhex(stamp))
        elif '--internal-verify-std-packs' in args:
            self.assertEqual(args, (cwd / 'bin/kova', '--internal-verify-std-packs', cwd / seed.ASSETS))
            self.assertFalse(any(k.startswith('KOVA') for k in options['env']))
        elif cwd == self.root:  # current runtime, not the seed runtime
            self.assertNotIn('KOVA_TOOL_LINKER_DIR', options['env'])
            prefix = args[args.index('--into') + 1]
            self.reference_assets(prefix)
            (prefix / 'bin/kova').write_text('reference')
        elif '--internal-finish-compiler' in args:
            self.assertEqual(args[-3].read_text(), 'unfilled')
            args[-1].write_text(self.product)
        elif args[0] in ('cmp', 'diff'):
            subprocess.run(args, cwd=cwd, check=True)
        else:
            self.assertEqual('--release' in args, self.product == 'release A')
            driver = args[args.index('build') - 1]
            self.drivers.append(driver.read_text())
            self.build_envs.append(dict(arg.split('=', 1) for arg in args[args.index('-i') + 1:args.index('build') - 1]))
            self.assertIn(f'CC=cc -L{self.root}/vendor/cread/{seed_build.linux_host()}', args)
            self.assertFalse(any(str(a).startswith('LIBRARY_PATH=') for a in args))
            binary = Path(args[-2].removeprefix('--out-dir=')) / Path(args[-1]).name
            if binary.name == 'kova_threads':
                if self.threaded_product is not None:
                    binary.write_text(self.threaded_product)
                    binary.chmod(0o755)
                return
            products = {'builder': 'unfilled', 'A': 'B', 'B': 'B' if self.deterministic else 'C'}
            binary.write_text(products[driver.read_text()])

    def request(self, name, mode='fast', **options):
        return verify_switch.bootstrap(self.root, self.root / name, 'source', mode=mode, **options)

    def assets(self, assets):
        for name in verify_switch.STD_ASSETS:
            (assets / name).write_bytes(b'generated')

    def install(self, root, prefix, binary, metadata, env, queue, environment):
        self.assertEqual(binary.read_text(), self.product)
        self.assertEqual(env['KOVA'], str(self.builder / 'bin/kova'))
        (prefix / seed.MUSL).mkdir(parents=True)
        (prefix / seed.MUSL / 'runtime-dev.idx').write_bytes(b'KOVARIX\x03' + b'y' * 32)
        self.assets(prefix / seed.ASSETS)

    def test_mac_bootstrap_builds_each_generation_and_binds_the_pair_without_zig(self):
        mac = 'macos-arm64'
        homes, drivers, final = set(), [], 'B'

        def run(cwd, driver, action, *args, env):
            if action == '--internal-finish-compiler':
                self.assertEqual(driver.read_text(), 'unfilled')
                args[0].write_text('A')
                return
            self.assertEqual(action, 'build')
            reuse = cwd.name == 'fast' and Path(env['HOME']).name == 'A'
            self.assertEqual('--no-cache' in args, not reuse)
            self.assertEqual(env.get('XDG_CACHE_HOME'), str(self.store) if reuse else None)
            self.assertNotIn(env['HOME'], homes)  # no generation reads another's cache
            homes.add(env['HOME'])
            self.assertEqual(env['CPATH'], str(self.root / 'vendor/cread' / mac))
            self.assertNotIn('LIBRARY_PATH', env)
            # Only the seed reads its own std; the rest use the checkout's install.
            first = driver == self.builder / 'bin/kova'
            self.assertEqual('KOVA_SELFHOST_STD_SOURCE' in env, first)
            self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], ('00' if first else '79') * 32)
            drivers.append(driver.read_text())
            command = args[-1].rpartition('/')[2]
            products = {'builder': 'unfilled', 'A': 'B', 'B': final}
            binary = Path(args[-2].removeprefix('--out-dir=')) / command
            binary.write_text(command if command == 'kova_threads' else products[driver.read_text()])
            binary.chmod(0o755)

        def install_darwin(prefix, binary, builder, *, fast):
            self.assertEqual(fast, prefix.parent.name == 'fast')
            self.assertEqual((Path.cwd(), binary.read_text(), builder), (self.root, 'A', self.builder))
            (prefix / seed.MUSL).mkdir(parents=True)
            (prefix / seed.MUSL / 'runtime-dev.idx').write_bytes(b'KOVARIX\x03' + b'y' * 32)
            self.assets(prefix / seed.ASSETS)

        def cross_install(root, native, target, cross, *, macos):
            self.assertEqual((cross, macos), ((self.root / 'kits.tar.gz', 'digest'), True))
            self.assertEqual((native / seed.ASSETS / 'commit').read_text(), 'source\n')
            shutil.copytree(native / seed.ASSETS, target / seed.ASSETS,
                            ignore=shutil.ignore_patterns('snapshot', 'std.inputs'))
            verify_switch.bind_std(target / seed.ASSETS, verify_switch.std_inputs(root))
            return verify_switch.runtime(root, target)

        with (patch.object(verify_switch.platform, 'system', return_value='Darwin'),
              patch.dict(os.environ, RUNNER_TEMP=str(self.root), LINUX_KITS='digest'),
              patch.object(native_assets, 'install_darwin', install_darwin),
              patch.object(verify_switch, 'cross_install', cross_install), patch.object(verify_switch, 'run', run)):
            binary, env = self.request('mac', 'hosted', cross=True, threaded=True)
            self.assertEqual(drivers, ['builder', 'A', 'B', 'B'])
            self.assertEqual(env, verify_switch.runtime(self.root, self.root / 'mac/target'))
            self.assertEqual(verify_switch.threaded_digest(binary), seed.digest(binary.with_name('kova-threads')))
            self.assertIn(f'manifest={self.pin} A=', (self.root / 'mac/builder.txt').read_text())
            self.assertIn(f'sha256={seed.digest(binary)} source=source', (self.root / 'mac/compiler.txt').read_text())
            drivers.clear()
            checks = []
            binary, env = self.request('fast', on_failure=checks)
            self.assertEqual(drivers, ['builder'])
            self.assertIn('failure stands', checks[0]())
            self.assertEqual(binary.read_text(), 'A')
            self.assertEqual(env, verify_switch.runtime(self.root, self.root / 'fast/reference'))
            self.assertNotIn(' B=', (self.root / 'fast/builder.txt').read_text())
            final = 'C'
            with self.assertRaisesRegex(ValueError, 'fixpoint mismatch'):
                self.request('drift', 'hosted', cross=True)
            with self.assertRaisesRegex(ValueError, 'whole install'):
                self.request('local', 'main')

    def test_fast_bootstrap_uses_the_current_compiler_for_std_without_a_reference(self):
        binary, env = self.request('local')
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertFalse((self.root / 'local/reference/bin/kova').exists())
        self.assertTrue((binary.with_name('kova-runtime') / 'std.inputs').is_file())

    def test_publication_is_independent_of_checkout_and_refuses_a_mixed_copy(self):
        binary, env = self.request('local')
        self.assertNotIn('KOVA_SELFHOST_STD_SOURCE', env)
        assets = binary.with_name('kova-runtime')
        snapshot = assets / 'snapshot'
        source = self.root / 'lib/std/main.kova'
        original = verify_switch.std_inputs(self.root)
        source.write_text('modified')
        self.assertEqual(verify_switch.std_inputs(snapshot), original)
        self.assertEqual(verify_switch.runtime(self.root, self.root / 'local/reference'), env)
        with self.assertRaisesRegex(ValueError, 'already published'):
            verify_switch.bind_std(assets, original)
        current = self.root / 'current'
        current.symlink_to(self.root / 'local/reference')
        self.assertEqual(verify_switch.runtime(self.root, current), env)
        for name in verify_switch.STD_ASSETS:
            asset = assets / name
            saved = asset.read_bytes()
            asset.write_bytes(b'foreign')
            with self.assertRaisesRegex(ValueError, 'changed runtime'):
                verify_switch.runtime(self.root, current)
            with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
                verify_switch.verify_snapshot(assets, snapshot, original, verify_switch.binding(assets, original))
            asset.write_bytes(saved)
        (snapshot / 'lib/std/main.kova').chmod(0o644)
        (snapshot / 'lib/std/main.kova').write_text('modified')
        with self.assertRaisesRegex(ValueError, 'source mismatch'):
            verify_switch.verify_snapshot(assets, snapshot, original, verify_switch.binding(assets, original))

    def test_index_writer_hashes_and_stages_the_package_without_its_commands(self):
        runtime = native_assets.runtime
        self.enterContext(chdir(self.root))
        self.enterContext(patch.dict(os.environ, CPATH=str(self.builder), LIBRARY_PATH=str(self.builder),
                                     KOVA_SELFHOST_STD_SOURCE=str(self.root / 'lib/std')))
        self.enterContext(patch.object(runtime.shutil, 'which', return_value='/bin/sh'))
        self.enterContext(patch.object(runtime.subprocess, 'run'))
        self.enterContext(patch.object(runtime, 'verify_indexes'))
        Path('c.h').touch()
        Path('cmd/kova').mkdir(parents=True)
        Path('cmd/kova/main.kova').touch()
        manifest = Path('kova.toml')
        runtime.WRITER.parent.mkdir()
        runtime.WRITER.touch()
        Path('tools/build_runtime.py').touch()

        def snapshot(name):
            work = self.root / name
            stamp = runtime.identity(self.builder)
            runtime.write_index(work, 'kova', work, stamp)
            return stamp, seed_build.sources(work / 'compiler')

        original = snapshot('original')
        for path in (self.input, manifest):
            saved = path.read_text()
            path.write_text(saved + '\n')
            changed = snapshot(f'changed-{path.name}')
            self.assertNotEqual(original[0], changed[0])
            self.assertNotEqual(original[1], changed[1])
            path.write_text(saved)
        self.assertEqual(original, snapshot('restored'))
        self.assertEqual(sorted(p.name for p in (self.root / 'original/compiler').rglob('*.kova')), ['local.kova', 'main.kova'])
        self.assertFalse((self.root / 'original/compiler/cmd/kova').exists())
        manifest.write_text('[deps]\nlocal = { path = "vendor/local" }')
        with self.assertRaisesRegex(ValueError, 'without dependencies'):
            list(runtime.writer_inputs())

    def test_runtime_build_covers_each_local_tier_and_backend(self):
        runtime = native_assets.runtime
        self.assertEqual([name for name, _ in runtime.variants(False)], ['runtime-dev'])
        full = dict(runtime.variants(True))
        self.assertEqual(set(full), {'runtime-dev', 'runtime-release', 'runtime-dev-threads', 'runtime-release-threads'})
        for name, flags in full.items():
            self.assertEqual('-DKOVA_INTERNAL_IO_AUTO=1' in flags, not name.endswith('-threads'))
            self.assertEqual('-DKOVA_TRACE=1' in flags, 'dev' in name)
            self.assertIn('-O2', flags)
            self.assertEqual('-mno-omit-leaf-frame-pointer' in flags, 'dev' in name)

    def test_native_pic_build_matches_the_host_not_the_first_written_target(self):
        runtime = native_assets.runtime
        (self.root / 'lib/std/kova.toml').write_text('[c]\nsources = ["math/sin.c"]')
        self.enterContext(patch('sys.platform', 'linux'))
        for arch, flags in [('aarch64', {'-march=armv8-a', '-mno-outline-atomics'}), ('x86_64', {'-march=x86-64'})]:
            dest = self.root / arch
            for triple in runtime.PINS:
                (dest / triple).mkdir(parents=True)
            with (self.subTest(arch=arch), chdir(self.root), patch('platform.machine', return_value=arch),
                  patch('subprocess.run') as run, patch('pathlib.Path.chmod'), patch('tarfile.open'),
                  patch.object(runtime.shutil, 'copyfile'), patch.object(runtime, 'check_fiber_tls') as checked):
                runtime.build_c(dest, self.root / 'obj', self.root, host_linker='ld')
                commands = [call.args[0] for call in run.call_args_list]
                # Only the static x86-64 release for the built-in linker may move CPU stacks.
                movable = self.root / 'obj/x86_64-linux-musl/runtime-release/object.o'
                self.assertEqual([cmd[-1] for cmd in commands if '-DKOVA_CPU_FIBERS=1' in cmd], [movable])
                checked.assert_any_call(movable, movable=True)
                for command in commands:
                    if '-fPIC' in command or f'--target={arch}-linux-musl' in command:
                        self.assertLessEqual(flags, set(command))
                    if 'vendor/mimalloc/src/static.c' in command:  # a library links the private one
                        self.assertEqual('-DMI_SKIP_COLLECT_ON_EXIT=1' in command, '-fPIC' not in command)
                outputs = {cmd[-1] for cmd in commands if '-o' in cmd}
                gnu = dest / f'{arch}-linux-gnu'
                self.assertIn(dest / 'std/math.so', outputs)
                self.assertIn(gnu / 'kova-heap.o', outputs)
                for mode in ('dev', 'release'):
                    self.assertIn(gnu / f'kova-runtime-{mode}-threads-library.o', outputs)
                for name, _ in runtime.variants(True):
                    for heap in ('', '-checked'):
                        self.assertIn(gnu / f'kova-{name}{heap}.o', outputs)
                        self.assertIn(dest / f'libkova-{name}{heap}.so', outputs)
        for system, arch in [('linux', 'unknown'), ('darwin', 'x86_64')]:
            with (patch('sys.platform', system), patch('platform.machine', return_value=arch),
                  self.assertRaisesRegex(ValueError, 'unsupported')):
                runtime.host_arch()

    def test_full_install_requires_both_linux_index_sets_with_one_identity(self):
        runtime = native_assets.runtime
        for triple in ('x86_64-linux-musl', 'aarch64-linux-musl'):
            directory = self.root / 'kova-runtime' / triple
            directory.mkdir(parents=True)
            for name, _ in runtime.variants(True):
                (directory / f'{name}.idx').write_bytes(b'KOVARIX\x03' + b'x' * 32)
        stamp = '78' * 32
        runtime.verify_indexes(self.root, stamp, True)
        index = directory / 'runtime-release-threads.idx'
        index.write_bytes(b'KOVARIX\x03' + b'y' * 32)
        with self.assertRaisesRegex(SystemExit, 'wrong runtime identity'):
            runtime.verify_indexes(self.root, stamp, True)
        index.unlink()
        with self.assertRaises(FileNotFoundError):
            runtime.verify_indexes(self.root, stamp, True)
        runtime.verify_indexes(self.root, stamp, False)

    def test_compiler_key_tracks_a_version_only_change(self):
        manifest = self.root / 'kova.toml'
        manifest.write_text('name = "example"\nversion = "1.2.3"\n')
        before = seed_build.compiler_sources(self.root)
        manifest.write_text('name = "example"\nversion = "1.2.4"\n')
        self.assertNotEqual(before, seed_build.compiler_sources(self.root))

    def test_asset_key_binds_both_writers_without_embedding_the_compiler_binary(self):
        writer = self.root / native_assets.runtime.WRITER
        writer.parent.mkdir()
        writer.write_text('one')
        hints = self.root / 'tools/std_demand.txt'
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('first')
        self.enterContext(patch.object(native_assets, 'c_inputs', return_value='c'))
        cache = self.enterContext(patch.object(native_assets, 'cached'))

        def inputs():
            metadata = seed_build.inputs(self.root, self.builder, 'development', self.pin)
            native_assets.install(self.root, self.root / 'prefix', binary, metadata, {}, [], {})
            return cache.call_args.args[3]()

        original = inputs()
        binary.write_text('other')
        rebuilt = inputs()
        self.assertNotEqual(original, rebuilt)
        self.assertEqual(original['stamp'], rebuilt['stamp'])
        writer.write_text('two')
        self.assertNotEqual(original['stamp'], inputs()['stamp'])
        writer.write_text('one')
        hints.write_text('more roots')
        self.assertNotEqual(original['stamp'], inputs()['stamp'])
        hints.write_text('roots')
        self.input.write_text('modified')
        changed = inputs()
        self.assertNotEqual(rebuilt['stamp'], changed['stamp'])
        self.assertNotEqual(rebuilt['builder'], changed['builder'])
        self.input.write_text('original')
        self.assertEqual(rebuilt, inputs())

    def test_cold_install_skips_reuse_and_rechecks_asset_inputs(self):
        writer = self.root / native_assets.runtime.WRITER
        writer.parent.mkdir()
        writer.write_text('index writer')
        hints = self.root / 'tools/std_demand.txt'
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('bridge')
        metadata = seed_build.inputs(self.root, self.builder, 'development', self.pin, reader_host='linux-arm64')

        def build(argv, **kwargs):
            self.assertEqual(argv[-1], '--cold')
            writer.write_text('changed')

        with (patch.object(native_assets, 'c_inputs', return_value='c'),
              patch.object(native_assets, 'cached', side_effect=AssertionError('unexpected reuse')),
              patch.object(subprocess, 'run', build),
              self.assertRaisesRegex(ValueError, 'asset inputs changed')):
            native_assets.install(self.root, self.root / 'prefix', binary, metadata, {}, [], {},
                                  cold=True, reader_host='linux-arm64')

    def test_install_rechecks_the_reader_of_its_own_machine(self):
        writer = self.root / native_assets.runtime.WRITER
        writer.parent.mkdir()
        writer.write_text('index writer')
        hints = self.root / 'tools/std_demand.txt'
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('compiler')
        self.enterContext(patch.object(native_assets, 'c_inputs', return_value='c'))
        self.enterContext(patch.object(subprocess, 'run'))
        self.enterContext(patch.object(seed_build.seed, 'verify'))
        for host in ('linux-x86_64', 'linux-arm64'):
            with (self.subTest(host=host), patch.object(seed_build, 'linux_host', return_value=host),
                  patch.object(native_assets, 'cached', lambda _, root, dest, inputs, build: build(dest, inputs()))):
                metadata = seed_build.inputs(self.root, self.builder, 'development', self.pin)
                native_assets.install(self.root, self.root / 'prefix', binary, metadata, {}, [], {})

    def test_successful_writer_must_produce_both_pack_forms(self):
        def produce(args, *, env, check):
            if args[1:-1] == ['--internal-std-prefix-image']:
                args[-1].write_bytes(b'image')
            elif args[1:-1] == ['--internal-std-pack', 'written']:
                args[-1].write_bytes(b'written')

        with patch.object(native_assets.subprocess, 'run', produce), self.assertRaisesRegex(ValueError, 'std-hosted.pack'):
            native_assets.write_std('A', self.root, {})

    def test_generated_packs_must_pass_the_installed_reader(self):
        def produce(args, *, env, check):
            if args[1] == '--internal-verify-std-packs':
                self.assertEqual(args[2], self.root)
                self.assertTrue(check)
                raise subprocess.CalledProcessError(1, args)
            args[-1].write_bytes(b'truncated')

        with patch.object(native_assets.subprocess, 'run', produce), self.assertRaises(subprocess.CalledProcessError):
            native_assets.write_std('A', self.root, {})

    def test_asset_store_reuses_only_complete_matching_outputs(self):
        self.enterContext(patch.object(native_assets.shared_build, 'STORE', self.store))
        builds = []

        def build(stage, metadata):
            builds.append(native_assets.baseline.digest(metadata))
            (stage / 'asset').write_text(self.input.read_text())

        def install(name):
            prefix = self.root / name
            native_assets.cached('example', self.root, prefix, lambda: {'source': self.input.read_text()}, build)
            return prefix / 'asset'

        install('one').write_text('private change')
        self.assertEqual(install('two').read_text(), 'original')
        self.input.write_text('new')
        self.assertEqual(install('three').read_text(), 'new')
        self.assertEqual(len(builds), 2)
        store = self.root / f'kova-example-{os.geteuid()}'
        (store / builds[-1] / 'install/asset').write_text('bad')
        with self.assertRaisesRegex(ValueError, 'damaged'):
            install('mixed')

    def test_native_darwin_variants_share_the_cross_objects_and_deployment_target(self):
        from macos_target import MACOS_MIN

        self.enterContext(chdir(self.root))
        Path('lib/std/kova.toml').write_text('[c]\nsources = ["math/a.c", "math/b.c", "crypto/a.c"]')
        sdk = build_darwin.SDK(dict(clang='cc', libtool='ar'), 'sdk', dict(sources=build_darwin.inputs(self.root)))
        dest = self.root / 'assets'
        with patch.object(subprocess, 'run') as run:
            build_darwin.build(self.root / 'work', dest, native_sdk=sdk)
        variants = {}
        shared = {}
        heaps = {}
        purges = {}
        for call in run.call_args_list:
            args = call.args[0]
            self.assertEqual(call.kwargs['env'], build_darwin.ENV)
            if args[0] == 'cc':
                self.assertIn(f'arm64-apple-macos{MACOS_MIN}', args)
                if '-dynamiclib' in args:
                    shared[args[args.index('-install_name') + 1]] = args[args.index('-o') + 2:]
                elif 'lib/runtime/object.c' in args:
                    runtime = args
                elif 'vendor/mimalloc/src/static.c' in args:
                    heaps[args[-1]] = '-DMI_SKIP_COLLECT_ON_EXIT=1' not in args
            else:
                self.assertIn('-D', args)
                name = args[args.index('-o') + 1].name
                if name != 'libkova-std.a':
                    variants[name] = runtime
                    purges[name] = heaps[args[-1]]
        self.assertEqual(len(variants), 6)
        self.assertEqual(shared.pop('@rpath/std/math.dylib'), ['std0.o', 'std1.o'])
        self.assertEqual(shared.pop('@rpath/std/crypto.dylib'), ['std2.o'])
        for mode in ('dev', 'release'):
            stem = f'libkova-runtime-{mode}-threads'
            self.assertEqual(shared.pop(f'@rpath/{stem}.dylib'), ['object.o', 'heap.o'])
            for suffix in ('', '-checked', '-library'):
                flags = variants[stem + suffix + '.a']
                self.assertEqual('-DKOVA_TRACE=1' in flags, mode == 'dev' and suffix != '-library')
                # build_darwin.py repeats these, as it runs on the Mac alone.
                self.assertLessEqual(set(native_assets.runtime.MODES[mode]), set(flags))
                self.assertEqual('-DKOVA_LIBRARY=1' in flags, suffix == '-library')
                self.assertEqual('-DKOVA_LINK_CHECKED_HEAP=1' in flags, suffix == '-checked')
                # A library can be unloaded, so its heap gives its memory back at exit.
                self.assertEqual(purges[stem + suffix + '.a'], suffix == '-library')
        self.assertFalse(shared)

    def test_darwin_c_key_tracks_browser_scripts_and_runtime_declarations(self):
        self.enterContext(chdir(self.root))
        sdk = build_darwin.SDK({}, 'sdk', {})
        with (patch.object(native_assets, 'headers', return_value=self.input.parent),
              patch.object(shutil, 'which', return_value=str(self.builder / 'bin/kova')),
              patch.object(native_assets.runtime.runtime_entries, 'header', return_value='one') as header):
            original = native_assets.darwin_c_inputs(sdk)
            Path('lib/std/main.kova').write_text('ignored')
            self.assertEqual(native_assets.darwin_c_inputs(sdk), original)
            header.return_value = 'two'
            self.assertNotEqual(native_assets.darwin_c_inputs(sdk), original)
            header.return_value = 'one'
            Path('lib/runtime/browser.mjs').touch()
            self.assertNotEqual(native_assets.darwin_c_inputs(sdk), original)

    def test_darwin_install_rechecks_pack_roots_before_publishing(self):
        self.enterContext(chdir(self.root))
        roots = Path('tools/std_demand.txt')
        roots.parent.mkdir()
        roots.write_text('original')
        writer = native_assets.runtime.WRITER
        writer.write_text('writer')
        sdk = build_darwin.SDK({}, 'sdk', {})
        prefix = self.root / 'install'

        def index(args, **kwargs):
            _, directory, stamp, mode = args
            self.assertEqual(mode, 'darwin')
            mac = directory / 'kova-runtime/aarch64-macos'
            mac.mkdir(parents=True)
            for name in ('runtime-dev.idx', 'runtime-release.idx'):
                (mac / name).write_bytes(b'KOVARIX\x03' + bytes.fromhex(stamp))

        def compile_writer(work, *args):
            (work / 'install').mkdir()
            (work / 'runtime_index').touch()

        with (patch.object(build_darwin, 'sdk_inputs', return_value=sdk), patch.object(build_darwin, 'build'),
              patch.object(seed_build, 'PUBLIC', {'macos-arm64': seed_build.PublicSeed('', self.pin, '')}),
              patch.object(native_assets.runtime, 'build_index_writer', compile_writer),
              patch.object(subprocess, 'run', index),
              patch.object(native_assets, 'write_std', side_effect=lambda *args: roots.write_text('modified')),
              self.assertRaisesRegex(ValueError, 'asset inputs changed')):
            native_assets.install_darwin(prefix, self.input, self.builder)
        self.assertFalse(prefix.exists())

    def darwin_bundle(self):
        (self.root / 'lib/std/kova.toml').touch()
        bundle = self.root / 'darwin'
        bundle.mkdir()
        for name in build_darwin.ARCHIVES:
            (bundle / name).write_text('native ' + name)
        record = dict(recipe=seed.digest(Path(build_darwin.__file__)), sources=build_darwin.inputs(self.root),
                      host='macos-arm64', sdk='15', sdk_build='test', clang='clang',
                      flags={'common': ['-O2']}, tools={'clang': 'cc', 'libtool': 'ar'},
                      archives={n: seed.digest(bundle / n) for n in build_darwin.ARCHIVES})
        manifest = bundle / 'manifest.json'
        manifest.write_text(json.dumps(record))
        self.enterContext(patch.dict(os.environ, GITHUB_ACTIONS='true', RUNNER_TEMP=str(self.root),
                                     DARWIN_MANIFEST=seed.digest(manifest)))
        return bundle

    @patch.object(std_objects.runtime, "host_arch", return_value="x86_64")
    def test_one_different_pie_member_keeps_the_whole_host_batch(self, _host):
        (self.root / 'lib/std/kova.toml').write_text('[c]\nsources = ["math/a.c", "math/b.c"]')
        assets = self.root / 'kit'
        for triple in std_objects.targets():
            dest = assets / 'std-pie' / triple
            (dest / 'math').mkdir(parents=True)
            (dest / 'abi').write_text('bundled-musl' if triple.endswith('musl') else 'glibc-2.34')
            (dest / 'math/a.c.o').write_bytes(b'same')
            (dest / 'math/b.c.o').write_bytes(triple.encode())
        with chdir(self.root):
            std_objects.bind(assets, '00' * 32)
        host = assets / 'std-pie' / std_objects.targets()[0]
        self.assertEqual((host / 'math/a.c.o').read_bytes(), b'same')
        self.assertEqual((host / 'math/b.c.o').read_bytes(), host.name.encode())
        self.assertNotIn('same-as-musl', (host / 'receipts').read_text())

    def test_release_install_binds_only_c_and_rechecks_both_transfers_before_publication(self):
        (self.root / 'lib/std/kova.toml').write_text('[c]\nsources = ["math/sin.c"]')
        bundle = self.darwin_bundle()
        darwin = bundle, seed.digest(bundle / 'manifest.json')
        proof = self.root / 'proof'
        binary = proof / 'C/kova'
        binary.parent.mkdir(parents=True)
        (proof / 'source').symlink_to(self.root)
        tag = b'Kova:compiler:v1Kova:content-id:'
        identity = hashlib.sha256(b'Kova linked compiler v1' + tag + bytes(64)).digest()
        binary.write_bytes(tag + identity * 2)
        linux = proof / 'reference'
        assets = linux / seed.ASSETS
        stamp = b'x' * 32
        for arch in ('x86_64', 'aarch64'):
            directory = linux / seed.RUNTIMES[arch]
            directory.mkdir(parents=True)
            for name, _ in native_assets.runtime.variants(True):
                (directory / f'{name}.idx').write_bytes(b'KOVARIX\x03' + stamp)
        self.assets(assets)
        (assets / 'commit').write_text('source\n')
        package = self.root / 'kova.toml'
        package.write_text('version = "1.2.3"\n' + package.read_text())
        # Publication seals the archives, not how their object files were built.
        archive = 'x86_64-windows/libkova-runtime-dev.a'

        def windows(assets):
            (assets / archive).parent.mkdir()
            (assets / archive).write_bytes(b'Windows archive')

        self.enterContext(patch('build_windows.release', windows))
        from release import kits as release_kits, linux_kits
        transfer = self.root / 'kits.tar.gz'
        staging = self.root / 'kits'
        for name in (*build_android.TARGETS, *linux_kits.runtime.PINS, linux_kits.runtime.BROWSER,
                     'include', *linux_kits.RUNTIMES):
            (staging / name).mkdir(parents=True)
        for triple in build_android.TARGETS:
            for name in release_kits.INSTALL:
                (staging / triple / name).write_bytes(b'!<arch>\nAndroid')
        with tarfile.open(transfer, 'w:gz') as tar:
            tar.add(staging, 'source')
        kits = transfer, seed.digest(transfer)
        checked = self.enterContext(patch.object(release_seed.version, 'check_install'))
        self.enterContext(patch('platform.machine', return_value='x86_64'))
        self.enterContext(patch('sys.platform', 'linux'))
        for triple in std_objects.targets():
            dest = assets / 'std-pie' / triple
            (dest / 'math').mkdir(parents=True)
            (dest / 'abi').write_text('bundled-musl' if triple.endswith('musl') else 'glibc-2.34')
            (dest / 'math/sin.c.o').write_bytes(b'object')
        with chdir(self.root):
            std_objects.bind(assets, stamp.hex())
        verify_switch.bind_std(assets, verify_switch.std_inputs(self.root))
        writer = linux / 'runtime_index'
        writer.write_text('writer')
        product = dict(product='kova', flags=['--no-cache', '--release'], sha256=seed.digest(binary),
                       driver=seed.digest(binary), linked_id=identity.hex(),
                       coverage=dict(matched=18, total=20, plans=1, rows=21,
                                     replayed=4, callers=5, spliced=6, sites=7))
        target = 'linux-arm64'
        receipt = proof / 'release.json'
        receipt.write_text(json.dumps(dict(source='source', target=target, checks=True,
                                           parent=seed_build.PUBLIC[target].manifest,
                                           builds=dict(B=product, C=product),
                                           std_writer='bridge', assets=seed.inventory(assets),
                                           index_writer=seed.digest(writer), runtime_id=stamp.hex())))
        expected = seed.digest(receipt)
        dest = self.root / 'install'
        for path, message in [(receipt, 'manifest SHA'), (binary, 'release compiler'), (writer, 'index writer'),
                              (assets / 'std-written.pack', 'assets changed'),
                              (assets / 'std-pie/aarch64-linux-musl/math/sin.c.o', 'assets changed'),
                              (directory / 'runtime-dev.idx', 'assets changed'),
                              (transfer, 'Linux kit SHA'), (bundle / build_darwin.ARCHIVES[0], 'Darwin archive SHA')]:
            with self.subTest(path=path):
                original = path.read_bytes()
                path.write_bytes(b'changed')
                with self.assertRaisesRegex(ValueError, message):
                    release_seed.install(proof, expected, darwin, dest, target, kits=kits)
                self.assertFalse(dest.exists())
                path.write_bytes(original)
        self.assertEqual(release_seed.install(proof, expected, darwin, dest, target, kits=kits), product['sha256'])
        checked.assert_called_once()
        self.assertEqual(checked.call_args.args[1:], ('1.2.3', 'source'))
        moved = dest.rename(self.root / 'moved')
        self.assertEqual(set(p.name for p in moved.iterdir()), {'kova', 'kova-runtime'})
        self.assertEqual(seed.digest(moved / 'kova'), product['sha256'])
        installed = moved / 'kova-runtime'
        self.assertFalse(installed.is_symlink())
        self.assertEqual((installed / 'snapshot/driver').read_bytes(), identity + stamp)
        snapshot = installed / 'snapshot'
        self.assertEqual((snapshot / 'seal').read_text(),
                         verify_switch.seal(installed, snapshot, distribution=True))
        for table, root in [('sources', snapshot), ('runtime', installed), ('headers', installed)]:
            for row in (snapshot / table).read_text().splitlines():
                pin, name = row.split(' ', 1)
                self.assertFalse(Path(name).is_absolute())
                self.assertEqual(pin, 'sha256:' + seed.digest(root / name))
        std_objects.verify(installed)
        self.assertIn(archive, (snapshot / 'runtime').read_text())
        for triple in build_android.TARGETS:
            for name in release_kits.INSTALL:
                self.assertIn(f'{triple}/{name}', (snapshot / 'runtime').read_text())
        self.assertIn('std-pie/aarch64-linux-musl/math/sin.c.o', (snapshot / 'manifest').read_text())
        self.assertNotIn('std-pie/', (snapshot / 'runtime').read_text())
        # A second publication has different inodes and must still archive identically.
        release_seed.install(proof, expected, darwin, dest, target, kits=kits)
        self.assertEqual(seed.inventory(dest), seed.inventory(moved))
        self.assertFalse((installed / 'std-pie/x86_64-linux-gnu/math/sin.c.o').exists())
        (installed / 'std-pie/x86_64-linux-musl/math/sin.c.o').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'wrong std PIE receipts'):
            std_objects.verify(installed)
        self.assertEqual((installed / 'aarch64-macos/runtime-release.idx').read_bytes(), b'KOVARIX\x03' + stamp)

    def test_darwin_cache_hit_needs_no_mac_but_a_one_byte_edit_misses(self):
        bundle = self.darwin_bundle()
        self.enterContext(patch.dict(os.environ, GITHUB_ACTIONS='', KOVA_REMOTE_HOST='', KOVA_REMOTE_DARWIN=''))
        self.enterContext(patch.object(native_assets.shared_build, 'STORE', self.store))

        def produce(root, dest, metadata):
            self.assertEqual(metadata['sources'], build_darwin.inputs(root))
            native_assets.shared_build.materialize(bundle, dest, root)

        with patch.object(native_assets, 'remote_darwin', produce):
            first, stamp = native_assets.darwin(self.root, self.root / 'first')
        cached, repeated = native_assets.darwin(self.root, self.root / 'cached')
        self.assertEqual(stamp, repeated)
        self.assertEqual(seed.inventory(first), seed.inventory(cached))
        (self.root / 'lib/runtime/object.c').write_text('originaL')
        with self.assertRaisesRegex(verify_switch.NotRun, 'KOVA_REMOTE_HOST'):
            native_assets.darwin(self.root, self.root / 'changed')

    def test_darwin_install_requires_the_toolchain_identity(self):
        bundle = self.darwin_bundle()
        manifest = bundle / 'manifest.json'
        record = json.loads(manifest.read_bytes())
        del record['tools']['libtool']
        manifest.write_text(json.dumps(record))
        with self.assertRaisesRegex(ValueError, 'build identity'):
            build_darwin.install(self.root, self.root / 'target', bundle, seed.digest(manifest))

    def test_darwin_install_refuses_stale_sources_and_mixed_or_missing_archives(self):
        bundle = self.darwin_bundle()
        expected = seed.digest(bundle / 'manifest.json')
        dest = self.root / 'target'
        with self.assertRaisesRegex(ValueError, 'manifest SHA'):
            build_darwin.install(self.root, dest, bundle, 'wrong')
        src = self.root / 'lib/runtime/object.c'
        src.write_text('originaL')
        with self.assertRaisesRegex(ValueError, 'inputs changed'):
            build_darwin.install(self.root, dest, bundle, expected)
        src.write_text('original')
        archive = bundle / build_darwin.ARCHIVES[-1]
        archive.write_text('wrong')
        with self.assertRaisesRegex(ValueError, 'archive SHA'):
            build_darwin.install(self.root, dest, bundle, expected)
        archive.unlink()
        with self.assertRaisesRegex(ValueError, 'missing Darwin'):
            build_darwin.install(self.root, self.root / 'other', bundle, expected)

    def transfer(self, *, threaded=False):
        self.darwin_bundle()
        producer, consumer = self.root / 'producer', self.root / 'bootstrap'
        _, original = self.request('producer', 'hosted', threaded=threaded)
        verify_switch.export_install(producer, consumer, 'commit')
        return consumer, original

    def test_package_worker_checks_the_compiler_it_imports(self):
        consumer, _ = self.transfer()
        g = batch.Gate(self.root, {'shard': 'package'}, 'commit')
        g.root = self.root
        binary, _ = g.import_worker(consumer)
        self.check_driver(binary)
        binary.write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'wrong development compiler'):
            g.import_worker(consumer)

    def test_case_worker_rejects_wrong_darwin_manifest(self):
        consumer, _ = self.transfer()
        with patch.dict(os.environ, DARWIN_MANIFEST='wrong'), self.assertRaisesRegex(ValueError, 'manifest SHA'):
            verify_switch.import_install(self.root, consumer, 'commit')

    def test_without_a_mac_the_worker_installs_linux_and_names_what_it_leaves_out(self):
        consumer, _ = self.transfer()
        with patch.dict(os.environ, DARWIN_MANIFEST='', ANDROID_NDK_HOME='/missing-ndk'), redirect_stdout(io.StringIO()) as out:
            binary, _ = verify_switch.import_install(self.root, consumer, 'commit')
            with patch.object(shutil, 'which', return_value=None):
                line, *other = batch.unlinked({'lanes': {'native-probes': ['why']}}, {'cases', 'native-probes'})
            self.assertEqual(batch.unlinked({'lanes': {}}, {'check-docs', 'kova-check'}), [])
        self.assertIn('not run: macOS cross install: no hosted Mac', out.getvalue())
        self.check_driver(binary)
        self.assertFalse((binary.parent / 'kova-runtime' / seed.RUNTIMES['arm64']).exists())
        self.assertIn('cases other_target', line)
        for requirement, probes in [('no macOS archives', ['cli-build-outputs', 'static-macho-zero-fill']),
                                    ('no Android NDK', ['android-ndk']),
                                    ('no Emscripten', ['page-c-dev', 'page-c-release', 'page-run-c', 'page-tests-c'])]:
            for probe in probes:
                self.assertTrue(any(row.startswith(f'not run: probe {probe}: {requirement}:') for row in other), probe)
        with patch.object(shutil, 'which', return_value='emcc'), patch.object(build_android, 'toolchain', return_value=True):
            self.assertEqual(batch.unlinked({'lanes': {'native-probes': ['why']}}, {'cases', 'native-probes'}), [])

    def test_transfer_uses_bootstrap_assets_and_native_darwin_archives(self):
        consumer, original = self.transfer()
        with self.assertRaisesRegex(ValueError, 'bootstrap commit'):
            verify_switch.import_install(self.root, consumer, 'older')
        std = self.root / 'lib/std/main.kova'
        std.write_text('changed')
        with self.assertRaisesRegex(ValueError, 'installed std source mismatch'):
            verify_switch.import_install(self.root, consumer, 'commit')
        std.write_text('original')
        # A consistent transfer checksum alone does not bind the std to this build.
        record = consumer / 'linux' / seed.ASSETS / 'std.inputs'
        saved = record.read_bytes()
        checksum = consumer / 'linux.sha256'
        record.write_bytes(bytes(64))
        checksum.write_text(seed_build.sources(consumer / 'linux'))
        with self.assertRaisesRegex(ValueError, 'std binding mismatch'):
            verify_switch.import_install(self.root, consumer, 'commit')
        record.write_bytes(saved)
        checksum.write_text(seed_build.sources(consumer / 'linux'))
        archive = consumer / 'linux' / seed.MUSL / 'libkova-std.a'
        archive.write_bytes(b'foreign')
        with self.assertRaisesRegex(ValueError, 'runtime mismatch'):
            verify_switch.import_install(self.root, consumer, 'commit')
        archive.unlink()

        with patch.object(verify_switch, 'run', wraps=self.run_command) as run:
            g = batch.Gate(self.root, {'shard': 'cases-1'}, 'commit')
            g.root = self.root
            moved, env = g.import_worker(consumer)
        mac = consumer / 'dev' / seed.RUNTIMES['arm64']
        self.assertEqual((mac / 'libkova-std.a').read_text(), 'native libkova-std.a')
        self.assertEqual(run.call_args.args[1], consumer / 'linux/runtime_index')
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], original['KOVA_SELFHOST_RUNTIME_ID'])
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_BIN'], str(moved.parent))
        self.check_driver(moved)
        self.assertEqual(Path(env['KOVA_SELFHOST_STD_PREFIX']).read_text(), 'generated')
        moved.write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'compiler'):
            verify_switch.import_install(self.root, consumer, 'commit')

    def check_driver(self, binary):
        driver = binary.with_name('kova-runtime') / 'snapshot/driver'
        self.assertEqual(driver.read_bytes(), bytes.fromhex(verify_switch.digest(binary)) + b'y' * 32)

    def test_threaded_fixture_uses_the_selected_candidate_and_its_own_binding(self):
        self.threaded_product = 'threads'
        for mode, selected in [('fast', 'A'), ('hosted', 'B')]:
            binary, _ = self.request(mode, mode, threaded=True)
            self.assertEqual(self.drivers[-1], selected)
            self.check_driver(binary)
            fixture = binary.with_name('kova-threads')
            binding = binary.with_name('kova-runtime') / 'snapshot/driver-threads'
            self.assertEqual(fixture.read_text(), 'threads')
            self.assertEqual(binding.read_bytes(), bytes.fromhex(verify_switch.digest(fixture)) + b'y' * 32)

    def test_transfer_authenticates_and_rebinds_the_threaded_fixture(self):
        self.threaded_product = 'threads'
        consumer, _ = self.transfer(threaded=True)
        fixture = consumer / 'linux/bin/kova-threads'
        fixture.write_text('wrong')
        with self.assertRaisesRegex(ValueError, 'runtime mismatch'):
            verify_switch.import_install(self.root, consumer, 'commit')
        fixture.write_text('threads')
        binary, _ = verify_switch.import_install(self.root, consumer, 'commit')
        self.assertEqual(verify_switch.threaded_digest(binary), verify_switch.digest(fixture))
        fixture.write_text(binary.read_text())
        with self.assertRaisesRegex(ValueError, 'duplicates'):
            verify_switch.threaded_digest(binary)
        fixture.write_text('foreign')
        with self.assertRaisesRegex(ValueError, 'wrong driver-threads'):
            verify_switch.threaded_digest(binary)
        binary.with_name('kova-threads').unlink()
        with self.assertRaisesRegex(ValueError, 'missing'):
            verify_switch.threaded_digest(binary)

    def test_threaded_fixture_rejects_missing_or_duplicate_output(self):
        for name, product, error in [('missing', None, 'missing product'), ('copy', 'A', 'duplicates')]:
            self.threaded_product = product
            with self.assertRaisesRegex(ValueError, error):
                self.request(name, threaded=True)

    def test_unsharded_and_persistent_installs_keep_native_assets_beside_the_selected_compiler(self):
        self.darwin_bundle()
        for mode in ('hosted', 'main', 'install'):
            with self.subTest(mode=mode):
                binary, env = self.request(mode, mode, cross=mode != 'install')
                self.assertEqual(binary.read_text(), 'A' if mode == 'main' else 'B')
                self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
                prefix = binary.with_name('kova-runtime') / 'std-prefix.image'
                self.assertTrue(prefix.samefile(env['KOVA_SELFHOST_STD_PREFIX']))
                self.assertEqual(prefix.read_text(), 'generated')
                moved = (self.root / mode).rename(self.root / f'{mode}-moved')
                self.check_driver(moved / binary.relative_to(self.root / mode))

    def test_cross_requires_verified_darwin_assets(self):
        bundle = self.darwin_bundle()
        binary, env = self.request('single', 'main', cross=True)
        self.assertEqual(binary.read_text(), 'A')
        self.assertEqual(self.drivers, ['builder', 'A', 'B'])
        self.assertEqual(Path(env['KOVA_SELFHOST_RUNTIME_BIN']), self.root / 'single/target/bin')
        (bundle / build_darwin.ARCHIVES[-1]).write_text('wrong')
        with self.assertRaisesRegex(ValueError, 'archive SHA'):
            self.request('corrupt', 'main', cross=True)

    def test_hosted_arm_uses_the_native_seed_and_reader(self):
        with patch.object(seed_build.platform, 'machine', return_value='aarch64'):
            binary, _ = self.request('hosted', 'hosted')
        self.assertEqual(binary.read_text(), 'B')

    def test_one_build_then_main_compares_only_the_two_self_builds(self):
        binary, env = self.request('local')
        self.assertEqual(self.drivers, ['builder'])
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertEqual(binary.read_text(), 'A')
        binary, env = self.request('whole', 'main')
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertEqual(self.drivers, ['builder', 'builder', 'A', 'B'])
        self.assertEqual(binary.read_text(), 'A')
        self.assertIn(' C=', (self.root / 'whole/builder.txt').read_text())
        local, seed_env, first, last = self.build_envs
        self.assertEqual(local['XDG_CACHE_HOME'], str(self.store))
        self.assertEqual(local['KOVA_CACHE_MIB'], '1024')
        self.assertEqual((self.root / 'local/.git').read_text(), f'gitdir: {self.store}\n')
        self.assertNotIn('XDG_CACHE_HOME', seed_env)
        shared = 'KOVA_INTERNAL_BOOTSTRAP_STD_C'
        self.assertNotIn(shared, seed_env)
        self.assertNotIn(shared, env)
        self.assertTrue(Path(first[shared]).is_dir())
        for key in (shared, 'HOME', 'PATH', 'CPATH', 'CC'):
            self.assertEqual(first[key], last[key])
        for key in ('XDG_CACHE_HOME', 'TMPDIR'):
            self.assertNotEqual(first[key], last[key])
        self.deterministic = False
        with self.assertRaisesRegex(verify_switch.BootstrapFailure, 'fixpoint'):
            self.request('different', 'main')

    def test_failure_checks_a_cached_compiler_and_replaces_only_a_mismatch(self):
        checks = []
        self.request('local', on_failure=checks)
        cache = self.store / 'kova'
        cache.mkdir()
        self.assertIn('failure stands', checks.pop()())
        self.assertTrue(cache.exists())
        self.request('hit', on_failure=checks)
        self.product = 'correct'
        self.assertIn('DIFFERS', checks.pop()())
        self.assertFalse(cache.exists())
        binary, _ = self.request('retry')
        self.assertEqual(binary.read_text(), 'correct')
        self.assertEqual(self.drivers, ['builder'] * 3)
        self.assertNotIn('XDG_CACHE_HOME', self.build_envs[-1])

    def test_clean_build_detects_a_wrong_incremental_compiler(self):
        self.request('local')
        self.product = 'different'
        with self.assertRaisesRegex(ValueError, 'differs from clean'):
            self.request('clean', 'main')

    def test_compiler_store_separates_fast_modes(self):
        self.request('initial')
        self.product = 'release A'
        for name in ('cold', 'warm'):
            self.request(name, compiler_mode='release')
            self.assertIn('mode=release', (self.root / name / 'compiler.txt').read_text())
        self.product = 'A'
        self.request('development')
        self.assertEqual(self.drivers, ['builder', 'builder'])
        with self.assertRaisesRegex(ValueError, 'fast'):
            self.request('invalid', 'main', compiler_mode='release')

    def test_linker_choice_invalidates_the_native_build(self):
        self.request('initial')
        other = self.root / 'other'
        other.mkdir()
        (other / 'ld').symlink_to('/bin/sh')
        os.environ['KOVA_TOOL_LINKER_DIR'] = str(other)
        self.request('new-linker')
        self.assertEqual(self.drivers, ['builder', 'builder'])

    def test_bad_seed_even_on_hit(self):
        self.request('good')
        self.index.write_bytes(b'KOVARIX\x03' + b'x' * 32)
        with self.assertRaisesRegex(ValueError, 'changed seed file'):
            self.request('bad')
        self.assertEqual(self.drivers, ['builder'])

    def test_stale_compiler_even_with_its_own_checksum(self):
        self.request('original')
        entry, = self.store.glob('*/kova')
        self.input.write_text('changed')
        self.product = 'different compiler'
        self.request('edited')
        other, = set(self.store.glob('*/kova')) - {entry}
        entry.replace(other)
        entry.with_name('sha256').replace(other.with_name('sha256'))
        with self.assertRaisesRegex(ValueError, 'stored compiler digest mismatch'):
            self.request('stale')

    def test_non_executable_compiler(self):
        self.request('original')
        binary, = self.store.glob('*/kova')
        binary.chmod(0o444)
        with self.assertRaisesRegex(ValueError, 'stored compiler mode'):
            self.request('bad-mode')

    def test_corrupt_compiler(self):
        self.request('original')
        binary, = self.store.glob('*/kova')
        binary.chmod(0o755)
        binary.write_text('corrupt')
        binary.chmod(0o555)
        with self.assertRaisesRegex(ValueError, 'stored compiler digest mismatch'):
            self.request('corrupt')

    def test_no_publication_after_input_change_or_interruption(self):
        run = self.run_command

        def edit(*args, **options):
            run(*args, **options)
            self.input.write_text('changed')

        with patch.object(verify_switch, 'run', edit), self.assertRaisesRegex(ValueError, 'inputs changed'):
            self.request('stale')
        self.input.write_text('original')
        with patch.object(seed_build.baseline, 'publish', side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.request('interrupted')
        self.request('retry')
        self.assertEqual(self.drivers, ['builder'] * 3)
        self.input.write_text('changed')
        self.request('new')
        self.assertEqual(self.drivers, ['builder'] * 4)

    def test_two_requesters_build_once_and_receive_private_copies(self):
        ready = threading.Barrier(2, timeout=10)

        def request(name):
            ready.wait()
            return self.request(name)[0]

        with ThreadPoolExecutor(2) as pool:
            a, b = pool.map(request, ['left', 'right'])
        self.assertEqual(self.drivers, ['builder'])
        self.assertFalse(a.samefile(b))
        self.assertEqual(a.read_bytes(), b.read_bytes())


class Selection(unittest.TestCase):
    def test_install_shell_selects_tools_for_direct_builds(self):
        with (tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, KOVA_TOOL_LINKER_DIR=''),
              patch('sys.platform', 'linux'), patch('shutil.which', return_value='/usr/bin/ld.lld')):
            out = Path(tmp)
            binary = out / 'dev/bin/kova'
            binary.parent.mkdir(parents=True)
            binary.symlink_to('/bin/true')
            verify_switch.write_environment(out, binary, {})
            shell = '. "$1/env.sh"; command -v kova; echo "$KOVA"; echo "$CC"; echo "$CPATH"'
            lines = subprocess.check_output(['sh', '-c', shell, 'sh', tmp], text=True).splitlines()
            self.assertEqual(lines[:2], [str(binary)] * 2)
            self.assertIn('-fuse-ld=lld', lines[2])
            self.assertIn('-L', lines[2])
            self.assertIn('vendor/cread', lines[3])

    def test_each_platform_has_one_seed_and_a_missing_one_names_its_installer(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp):
            for system, machine, target in [('linux', 'x86_64', 'linux-x86_64'), ('linux', 'aarch64', 'linux-arm64'),
                                            ('darwin', 'arm64', 'macos-arm64')]:
                pin = seed_build.PUBLIC[target]
                with (patch.object(seed_build.sys, 'platform', system),
                      patch.object(seed_build.platform, 'machine', return_value=machine)):
                    self.assertEqual(seed_build.main_builder(), dict(manifest=pin.manifest, archive=pin.archive))
                with self.assertRaisesRegex(ValueError, f'{pin.manifest}; install it with: .*workflow.py seed'):
                    seed_build.location(pin.manifest)


class CompiledC(unittest.TestCase):
    """What the store of compiled runtime and std C is keyed by."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.linker, self.headers = self.root / 'ld', self.root / 'include'
        for name in ('ld', 'include/stddef.h', 'lib/std/text/text.c', 'lib/runtime/object.c',
                     'vendor/mimalloc/static.c', 'tools/build_runtime.py'):
            self.write(name, 'original')
        digest = native_assets.runtime.digest
        self.enterContext(patch.object(native_assets.runtime, 'PINS', {}))
        self.enterContext(patch.object(native_assets.runtime, 'host_arch', return_value='x86_64'))
        self.enterContext(patch.object(native_assets.runtime, 'digest',
                                       lambda path: 'tool' if path.parent == Path('/usr/bin') else digest(path)))
        self.enterContext(patch.object(native_assets, 'headers', return_value=self.headers))

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def keys(self):
        """The key of the objects, and the C's part in an install's identity."""
        return [native_assets.c_inputs(self.root, self.linker, compiled=compiled) for compiled in (True, False)]

    def test_only_what_c_can_read_compiles_it_again(self):
        for name, compiles in (('lib/std/text/text.kova', False), ('lib/std/text/NOTES.md', False),
                               ('vendor/mimalloc/readme.md', False), ('lib/std/text/text.c', True),
                               ('lib/std/text/text.h', True), ('lib/std/text/copy.S', True),
                               ('lib/std/text/table.inc', True), ('lib/std/text/table.txt', True),
                               ('lib/std/text/table', True), ('lib/std/kova.toml', True),
                               ('lib/runtime/object.c', True), ('vendor/mimalloc/static.c', True),
                               ('tools/build_runtime.py', True), ('include/stddef.h', True), ('ld', True)):
            with self.subTest(name=name):
                objects, identity = self.keys()
                self.write(name, 'changed')
                self.assertEqual(self.keys()[0] != objects, compiles)
                self.assertNotEqual(self.keys()[1], identity)

    def test_no_c_includes_a_file_left_out_of_the_key(self):
        suffix = '|'.join(map(re.escape, native_assets.NOT_C))
        reads = re.compile(rf'(?:include|incbin|embed)\b[^\n]*(?:{suffix})[">]')
        root = Path(__file__).resolve().parents[2]
        for folder in ('lib/runtime', 'lib/std', 'vendor/mimalloc'):
            for path in native_assets.runtime.files(root / folder):
                if path.suffix not in native_assets.NOT_C:
                    self.assertIsNone(reads.search(path.read_text(errors='replace')), path)

    def test_the_linkers_place_is_apart_from_the_other_tools(self):
        def record(linker):
            with (patch.object(seed_build.seed, 'linker', return_value=linker),
                  patch.object(seed_build.baseline, 'tool_files', repr)):
                return seed_build.toolchain()

        here, there = record(Path('/a/ld')), record(Path('/b/ld'))
        self.assertEqual(here['tools'], there['tools'])
        self.assertNotEqual(here['linker_file'], there['linker_file'])
