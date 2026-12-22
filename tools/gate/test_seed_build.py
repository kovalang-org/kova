"""Exercise the seed route and its publication protocol without real compilers."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import threading
import unittest
from unittest.mock import patch

import batch
import verify_switch
import build_darwin
import native_assets
import seed_build
import std_objects
from bootstrap import release_seed, seed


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

    def test_successful_exit_does_not_prove_all_tests_ran(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))

        def run(name, args, env):
            flag = '--list' if name == 'list' else '--no-cache'
            self.assertEqual(args, ['C', 'test', flag, 'compiler'])
            (root / f'{name}.log').write_text(logs[name])

        logs = {'list': 'package kova_selfhost at compiler\na.test.kova: first\n',
                'tests': 'pass  a.test.kova "first"\n1 test: 1 passed, 0 failed\n'}
        release_seed.check_package(run, root, 'C', {})
        logs['list'] += 'b.test.kova: second\n'
        with self.assertRaisesRegex(ValueError, 'missing.*second'):
            release_seed.check_package(run, root, 'C', {})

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
            product.write_text('changed' if name == mismatch else mode + command)
            return product

        mismatch = None
        self.assertEqual(release_seed.qualify(build, bridge, fmt), root / 'C')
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
                release_seed.qualify(build, bridge, fmt)


class NativeBuild(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        (self.root / 'compiler').mkdir()
        (self.root / 'compiler/kova.toml').write_text('name = "example"')
        for name in ('lib/std/main.kova', 'lib/runtime/object.c', 'docs/guide.md'):
            path = self.root / name
            path.parent.mkdir(parents=True)
            path.write_text('original')
        (self.root / 'vendor').symlink_to(verify_switch.ROOT / 'vendor')
        self.input = self.root / 'compiler/vendor/local/src/local.kova'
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
                                            tools={}, host=host)))
        self.store = self.root / 'store'
        self.enterContext(patch.multiple(seed_build, PIN=seed.digest(manifest), STORE=self.store))
        self.public_seed = {'linux-x86_64': seed_build.PublicSeed('source', seed_build.PIN, 'archive')}
        self.enterContext(patch.object(seed_build, 'location', return_value=self.builder))
        self.enterContext(patch.object(seed_build.baseline, 'tool_files', return_value='sdk'))
        self.enterContext(patch.object(seed, 'tools', return_value={}))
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

    def test_arm_release_reader_is_independent_of_seed_and_local_prefix(self):
        for host in ('linux-arm64', 'macos-arm64'):
            reader = self.root / 'vendor/cread' / host
            cread = release_seed.cread
            self.assertEqual(cread.reader_dirs(self.root, host, self.builder),
                             (self.builder / 'include', self.builder / 'lib'))
            self.assertEqual(cread.release_env(self.root, host), {'CC': f'cc -L{reader}', 'CPATH': str(reader)})
            metadata = seed_build.inputs(self.root, self.builder, reader_host=host)
            self.assertEqual(metadata['reader'], seed_build.sources(reader))
            self.assertNotEqual(metadata['reader'], seed_build.inputs(self.root, self.builder)['reader'])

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
            self.assertNotIn('KOVA_COMMAND_QUALIFY', options['env'])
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
            self.assertEqual((action, args[0]), ('build', '--no-cache'))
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
            binary = Path(args[1].removeprefix('--out-dir=')) / command
            binary.write_text(command if command == 'kova_threads' else products[driver.read_text()])
            binary.chmod(0o755)

        def install_darwin(prefix, binary, builder):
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

        with (patch.dict(seed_build.PUBLIC, {mac: seed_build.PublicSeed('source', seed_build.PIN, 'archive')}),
              patch.object(verify_switch.platform, 'system', return_value='Darwin'),
              patch.dict(os.environ, RUNNER_TEMP=str(self.root), LINUX_KITS='digest'),
              patch.object(native_assets, 'install_darwin', install_darwin),
              patch.object(verify_switch, 'cross_install', cross_install), patch.object(verify_switch, 'run', run)):
            binary, env = self.request('mac', 'hosted', cross=True, threaded=True)
            self.assertEqual(drivers, ['builder', 'A', 'B', 'B'])
            self.assertEqual(env, verify_switch.runtime(self.root, self.root / 'mac/target'))
            self.assertEqual(verify_switch.threaded_digest(binary), seed.digest(binary.with_name('kova-threads')))
            self.assertIn(f'manifest={seed_build.PIN} A=', (self.root / 'mac/builder.txt').read_text())
            final = 'C'
            with self.assertRaisesRegex(ValueError, 'fixpoint mismatch'):
                self.request('drift', 'hosted', cross=True)
            with self.assertRaisesRegex(ValueError, 'hosted run'):
                self.request('local', 'main')

    def test_a_hosted_mac_names_its_own_seed(self):
        with patch.dict(os.environ, GITHUB_ACTIONS='true'), patch.object(seed_build.sys, 'platform', 'darwin'):
            self.assertEqual(seed_build.main_builder()['manifest'], seed_build.PUBLIC['macos-arm64'].manifest)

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
        with self.assertRaisesRegex(ValueError, 'already published'):
            verify_switch.install_reference(self.root, current)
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

    def git_dependency(self):
        cache = self.root / 'user-cache'
        self.enterContext(patch.dict(os.environ, XDG_CACHE_HOME=str(cache)))
        manifest = self.root / 'compiler/kova.toml'
        manifest.write_bytes((verify_switch.ROOT / 'compiler/kova.toml').read_bytes())
        entry = cache / seed.KSTASH_ENTRY
        entry.mkdir(parents=True)
        source = entry / 'kova.toml'
        source.write_bytes(b'original')
        tree = hashlib.sha256(b'kova.toml\0' + hashlib.sha256(source.read_bytes()).digest()).hexdigest()
        self.enterContext(patch.object(seed, 'KSTASH_TREE', tree))
        return source

    def test_git_dependency_is_required_even_on_a_shared_hit(self):
        source = self.git_dependency()
        self.request('cold')
        self.request('hit')
        self.assertEqual(self.drivers, ['builder'])
        source.write_bytes(b'tampered')
        with self.assertRaisesRegex(ValueError, 'wrong SHA-256 for cached kstash'):
            self.request('changed')
        source.parent.rename(self.root / 'removed')
        with self.assertRaisesRegex(ValueError, 'missing offline compiler dependency'):
            self.request('missing')
        manifest = self.root / 'compiler/kova.toml'
        manifest.write_text(manifest.read_text().replace(seed.KSTASH['hash'], 'b3:' + '0' * 64))
        with self.assertRaisesRegex(ValueError, 'unexpected compiler Git dependency or hash'):
            self.request('wrong-hash')
        self.assertEqual(self.drivers, ['builder'])

    def test_git_dependency_is_private_to_each_generation_and_transferred(self):
        source = self.git_dependency()
        consumer, _ = self.transfer()
        caches = {seed.cache_home(env) for env in self.build_envs}
        self.assertEqual(len(caches), 3)
        for env in self.build_envs:
            self.assertEqual(env['GIT_ALLOW_PROTOCOL'], 'none')
        source.unlink()
        for cache in caches | {consumer / 'cache'}:
            seed.verify_dependency(cache / seed.KSTASH_ENTRY)
        g = batch.Gate(self.root, {'shard': 'package'}, 'commit')
        g.root = self.root
        with patch.object(verify_switch, 'verify_reference'):
            g.import_worker(consumer)
            self.assertEqual(seed.cache_home(g.env), consumer / 'cache')
            (consumer / 'cache' / seed.KSTASH_ENTRY / 'extra').touch()
            with self.assertRaisesRegex(ValueError, 'wrong SHA-256'):
                g.import_worker(consumer)

    def test_index_writer_hashes_and_stages_declared_dependencies(self):
        runtime = native_assets.runtime
        self.enterContext(chdir(self.root))
        self.enterContext(patch.dict(os.environ, CPATH=str(self.builder), LIBRARY_PATH=str(self.builder),
                                     KOVA_SELFHOST_STD_SOURCE=str(self.root / 'lib/std')))
        self.enterContext(patch.object(runtime.shutil, 'which', return_value='/bin/sh'))
        self.enterContext(patch.object(runtime.subprocess, 'run'))
        self.enterContext(patch.object(runtime, 'verify_indexes'))
        Path('compiler/src').mkdir()
        Path('compiler/c.h').touch()
        Path('compiler/kova.toml').write_text('[deps]\nlocal = { path = "vendor/local" }')
        Path('compiler/vendor/local/kova.toml').write_text('[deps]\nother = { path = "../other" }')
        other = Path('compiler/vendor/other')
        other.mkdir()
        (other / 'kova.toml').write_text('name = "other"')
        runtime.WRITER.parent.mkdir()
        runtime.WRITER.touch()
        Path('tools/build_runtime.py').touch()

        def snapshot(name):
            work = self.root / name
            stamp = runtime.identity(self.builder)
            runtime.write_index(work, 'kova', work, stamp)
            return stamp, seed_build.sources(work / 'compiler')

        original = snapshot('original')
        for path in (self.input, other / 'kova.toml'):
            saved = path.read_text()
            path.write_text(saved + '\n')
            changed = snapshot(path.name)
            self.assertNotEqual(original[0], changed[0])
            self.assertNotEqual(original[1], changed[1])
            path.write_text(saved)
        self.assertEqual(original, snapshot('restored'))
        external = other.rename(self.root / 'external')
        other.symlink_to(external)
        with self.assertRaisesRegex(ValueError, 'linked compiler dependency'):
            list(runtime.writer_inputs())

    def test_runtime_build_covers_each_local_tier_and_backend(self):
        runtime = native_assets.runtime
        self.assertEqual([name for name, _ in runtime.variants(False)], ['runtime-dev'])
        full = dict(runtime.variants(True))
        self.assertEqual(set(full), {'runtime-dev', 'runtime-release', 'runtime-dev-threads', 'runtime-release-threads'})
        for name, flags in full.items():
            self.assertEqual('-DKOVA_INTERNAL_IO_AUTO=1' in flags, not name.endswith('-threads'))
            self.assertEqual('-DKOVA_TRACE=1' in flags, 'dev' in name)
            self.assertEqual('-O2' in flags, 'release' in name)

    def test_native_pic_build_matches_the_host_not_the_first_written_target(self):
        runtime = native_assets.runtime
        (self.root / 'lib/std/kova.toml').write_text('[c]\nsources = ["math/sin.c"]')
        self.enterContext(patch('sys.platform', 'linux'))
        for arch, flags in [('aarch64', {'-march=armv8-a', '-mno-outline-atomics'}), ('x86_64', {'-march=x86-64'})]:
            dest = self.root / arch
            for triple in runtime.PINS:
                (dest / triple).mkdir(parents=True)
            with (self.subTest(arch=arch), chdir(self.root), patch('platform.machine', return_value=arch),
                  patch('subprocess.run') as run, patch('tarfile.open')):
                runtime.build_c(dest, self.root / 'obj', self.root, host_linker='ld')
                commands = [call.args[0] for call in run.call_args_list]
                for command in commands:
                    if '-fPIC' in command or f'--target={arch}-linux-musl' in command:
                        self.assertLessEqual(flags, set(command))
                outputs = {cmd[-1] for cmd in commands if '-o' in cmd}
                gnu = dest / f'{arch}-linux-gnu'
                self.assertIn(dest / 'std/math.so', outputs)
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

    def test_asset_key_binds_both_writers_without_embedding_the_compiler_binary(self):
        writer = self.root / native_assets.runtime.WRITER
        writer.parent.mkdir()
        writer.write_text('one')
        hints = self.root / 'src/std_demand.txt'
        hints.parent.mkdir(exist_ok=True)
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('first')
        self.enterContext(patch.object(native_assets, 'c_inputs', return_value='c'))
        cache = self.enterContext(patch.object(native_assets, 'cached'))

        def inputs():
            metadata = seed_build.inputs(self.root, self.builder)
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
        hints = self.root / 'src/std_demand.txt'
        hints.parent.mkdir(exist_ok=True)
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('bridge')
        metadata = seed_build.inputs(self.root, self.builder, reader_host='linux-arm64')

        def build(argv, **kwargs):
            self.assertEqual(argv[-1], '--cold')
            hints.write_text('changed')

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
        hints = self.root / 'src/std_demand.txt'
        hints.parent.mkdir(exist_ok=True)
        hints.write_text('roots')
        binary = self.root / 'kova'
        binary.write_text('compiler')
        self.enterContext(patch.object(native_assets, 'c_inputs', return_value='c'))
        self.enterContext(patch.object(subprocess, 'run'))
        self.enterContext(patch.object(seed_build.seed, 'verify'))
        for host in ('linux-x86_64', 'linux-arm64'):
            with (self.subTest(host=host), patch.object(seed_build, 'linux_host', return_value=host),
                  patch.object(native_assets, 'cached', lambda _, root, dest, inputs, build: build(dest, inputs()))):
                metadata = seed_build.inputs(self.root, self.builder)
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
        for call in run.call_args_list:
            args = call.args[0]
            self.assertEqual(call.kwargs['env'], build_darwin.ENV)
            if args[0] == 'cc':
                self.assertIn(f'arm64-apple-macos{MACOS_MIN}', args)
                if '-dynamiclib' in args:
                    shared[args[args.index('-install_name') + 1]] = args[args.index('-o') + 2:]
                elif 'lib/runtime/object.c' in args:
                    runtime = args
            else:
                self.assertIn('-D', args)
                name = args[args.index('-o') + 1].name
                if name != 'libkova-std.a':
                    variants[name] = runtime
        self.assertEqual(len(variants), 6)
        self.assertEqual(shared.pop('@rpath/std/math.dylib'), ['std0.o', 'std1.o'])
        self.assertEqual(shared.pop('@rpath/std/crypto.dylib'), ['std2.o'])
        for mode in ('dev', 'release'):
            stem = f'libkova-runtime-{mode}-threads'
            self.assertEqual(shared.pop(f'@rpath/{stem}.dylib'), ['object.o', 'heap.o'])
            for suffix in ('', '-checked', '-library'):
                flags = variants[stem + suffix + '.a']
                self.assertEqual('-DKOVA_TRACE=1' in flags, mode == 'dev' and suffix != '-library')
                self.assertEqual('-DKOVA_LIBRARY=1' in flags, suffix == '-library')
                self.assertEqual('-DKOVA_LINK_CHECKED_HEAP=1' in flags, suffix == '-checked')
        self.assertFalse(shared)

    def test_darwin_install_rechecks_pack_roots_before_publishing(self):
        self.enterContext(chdir(self.root))
        roots = Path('src/std_demand.txt')
        roots.parent.mkdir()
        roots.write_text('original')
        writer = native_assets.runtime.WRITER
        writer.parent.mkdir()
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
              patch.object(seed_build, 'PUBLIC', {'macos-arm64': seed_build.PublicSeed('', seed_build.PIN, '')}),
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
        package = self.root / 'compiler/kova.toml'
        package.write_text('version = "1.2.3"\n' + package.read_text())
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
                       driver=seed.digest(binary), linked_id=identity.hex())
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
                              (bundle / build_darwin.ARCHIVES[0], 'Darwin archive SHA')]:
            with self.subTest(path=path):
                original = path.read_bytes()
                path.write_bytes(b'changed')
                with self.assertRaisesRegex(ValueError, message):
                    release_seed.install(proof, expected, darwin, dest, target)
                self.assertFalse(dest.exists())
                path.write_bytes(original)
        self.assertEqual(release_seed.install(proof, expected, darwin, dest, target), product['sha256'])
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
        self.assertIn('std-pie/aarch64-linux-musl/math/sin.c.o', (snapshot / 'manifest').read_text())
        self.assertNotIn('std-pie/', (snapshot / 'runtime').read_text())
        # A second publication has different inodes and must still archive identically.
        release_seed.install(proof, expected, darwin, dest, target)
        self.assertEqual(seed.inventory(dest), seed.inventory(moved))
        (installed / 'std-pie/x86_64-linux-gnu/math/sin.c.o').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'wrong std PIE receipts'):
            std_objects.verify(installed)
        self.assertEqual((installed / 'aarch64-macos/runtime-release.idx').read_bytes(), b'KOVARIX\x03' + stamp)

    def test_darwin_cache_hit_needs_no_mac_but_a_one_byte_edit_misses(self):
        bundle = self.darwin_bundle()
        self.enterContext(patch.dict(os.environ, GITHUB_ACTIONS='', KOVA_REMOTE_HOST=''))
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
        with patch.dict(seed_build.PUBLIC, self.public_seed):
            _, original = self.request('producer', 'hosted', threaded=threaded)
        verify_switch.export_install(producer, consumer, 'commit')
        return consumer, original

    def test_package_requires_the_matching_reference_pair_and_std(self):
        consumer, _ = self.transfer()
        g = batch.Gate(self.root, {'shard': 'package'}, 'commit')
        g.root = self.root
        reference = self.root / 'zig-reference'
        self.reference_assets(reference)
        verify_switch.bind_std(reference / seed.ASSETS, verify_switch.std_inputs(self.root), portable=True)
        source = reference / 'source'
        source.write_text('older')
        with self.assertRaisesRegex(ValueError, 'reference commit'):
            g.import_worker(consumer)
        source.write_text('commit')
        for name in ('kova', 'cases'):
            with self.assertRaisesRegex(ValueError, 'invalid executable: .*' + name):
                g.import_worker(consumer)
            path = reference / 'bin' / name
            path.write_text(name)
            path.chmod(0o755)
        verify_switch.export_pair(reference, 'commit')
        for name in ('kova', 'cases'):
            path = reference / 'bin' / name
            path.write_text('changed')
            with self.assertRaisesRegex(ValueError, 'reference executable mismatch'):
                g.import_worker(consumer)
            path.write_text(name)
        record = reference / seed.ASSETS / 'std.inputs'
        saved = record.read_bytes()
        record.write_bytes(bytes(64))
        with self.assertRaisesRegex(ValueError, 'std binding mismatch'):
            g.import_worker(consumer)
        record.write_bytes(saved)
        binary, _ = g.import_worker(consumer)
        self.check_driver(binary)
        binary.write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'wrong development compiler'):
            g.import_worker(consumer)

    def test_fixture_workers_reject_missing_or_wrong_fixtures(self):
        g = batch.Gate(self.root, {'shard': 'suites'}, 'commit')
        consumer = self.root / 'bootstrap'
        with self.assertRaises(FileNotFoundError):
            g.import_worker(consumer)
        fixtures = self.root / 'fixtures'
        fixtures.mkdir()
        (fixtures / 'source').write_text('older')
        with self.assertRaisesRegex(ValueError, 'fixture commit'):
            g.import_worker(consumer)
        g.prefix.rename(fixtures)
        (fixtures / 'bin').mkdir()
        for name in ('kova', 'cases'):
            path = fixtures / 'bin' / name
            path.write_text(name)
            path.chmod(0o755)
        verify_switch.export_pair(fixtures, 'commit')
        (fixtures / 'bin/kova').write_text('damaged')
        with self.assertRaisesRegex(ValueError, 'fixture executable mismatch'):
            g.import_worker(consumer)

    def test_case_worker_rejects_wrong_darwin_manifest(self):
        consumer, _ = self.transfer()
        with patch.dict(os.environ, DARWIN_MANIFEST='wrong'), self.assertRaisesRegex(ValueError, 'manifest SHA'):
            verify_switch.import_install(self.root, consumer, 'commit')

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
        with patch.dict(seed_build.PUBLIC, self.public_seed):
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

    @patch.dict(os.environ, KOVA_COMMAND_QUALIFY='live-python')
    def test_unsharded_and_persistent_installs_keep_native_assets_beside_the_selected_compiler(self):
        self.darwin_bundle()
        with patch.dict(seed_build.PUBLIC, self.public_seed):
            for mode in ('hosted', 'main', 'install'):
                with self.subTest(mode=mode):
                    binary, env = self.request(mode, mode, cross=mode != 'install',
                                               reference=mode != 'install')
                    self.assertEqual(binary.read_text(), 'A' if mode == 'main' else 'B')
                    self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
                    prefix = binary.with_name('kova-runtime') / 'std-prefix.image'
                    self.assertTrue(prefix.samefile(env['KOVA_SELFHOST_STD_PREFIX']))
                    self.assertEqual(prefix.read_text(), 'generated')
                    oracle = self.root / mode / 'zig-reference' / seed.ASSETS
                    if mode == 'install':
                        self.assertFalse(oracle.exists())
                    else:
                        self.assertEqual((oracle / 'std-prefix.image').read_text(), 'wrong producer')
                    moved = (self.root / mode).rename(self.root / f'{mode}-moved')
                    self.check_driver(moved / binary.relative_to(self.root / mode))

    def test_cross_without_a_reference_still_requires_verified_darwin_assets(self):
        bundle = self.darwin_bundle()
        with patch.object(verify_switch, 'install_reference', side_effect=AssertionError):
            binary, env = self.request('single', 'main', cross=True)
            self.assertEqual(binary.read_text(), 'A')
            self.assertEqual(self.drivers, ['builder', 'A', 'B'])
            self.assertEqual(Path(env['KOVA_SELFHOST_RUNTIME_BIN']), self.root / 'single/target/bin')
            (bundle / build_darwin.ARCHIVES[-1]).write_text('wrong')
            with self.assertRaisesRegex(ValueError, 'archive SHA'):
                self.request('corrupt', 'main', cross=True)

    def test_hosted_arm_uses_the_native_seed_and_reader(self):
        pin = seed_build.PublicSeed('source', seed_build.PIN, 'arm-archive')
        with (patch.dict(os.environ, GITHUB_ACTIONS='true'), patch.object(seed_build.platform, 'machine', return_value='aarch64'),
              patch.dict(seed_build.PUBLIC, {'linux-arm64': pin})):
            self.assertEqual(seed_build.main_builder(), dict(manifest=pin.manifest, archive=pin.archive))
            binary, _ = self.request('hosted', 'hosted')
        self.assertEqual(binary.read_text(), 'B')

    def test_hosted_uses_the_public_seed_and_native_assets_and_shares_c(self):
        with patch.dict(seed_build.PUBLIC, self.public_seed), patch.object(seed_build, 'PIN', 'local'):
            binary, env = self.request('hosted', 'hosted')
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertEqual(self.drivers, ['builder', 'A', 'B'])
        self.assertEqual(binary.read_text(), 'B')
        self.assertFalse((self.root / 'hosted/reference/bin/kova').exists())
        verify_switch.export_install(self.root / 'hosted', self.root / 'share', 'source')
        self.assertEqual((self.root / 'share/dev/bin/kova').read_text(), 'B')

    def test_one_build_then_main_compares_only_the_two_self_builds(self):
        binary, env = self.request('local')
        self.assertEqual(self.drivers, ['builder'])
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertEqual(binary.read_text(), 'A')
        binary, env = self.request('whole', 'main')
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '79' * 32)
        self.assertEqual(self.drivers, ['builder', 'A', 'B'])
        self.assertEqual(binary.read_text(), 'A')
        self.assertIn(' C=', (self.root / 'whole/builder.txt').read_text())
        seed_env, first, last = self.build_envs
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
    def test_zig_byte_comparison_is_only_for_the_original_switch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for source, mode in [('a' * 40, 'reference'), (verify_switch.SWITCH_SHA, 'hosted')]:
                with self.assertRaisesRegex(ValueError, 'Zig byte comparisons'):
                    verify_switch.bootstrap(root, root / 'out', source, mode=mode, compare=True)
            self.assertFalse((root / 'out').exists())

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

    def test_default_receipt_identifies_compiler_not_runner(self):
        sha, binary, assets = 'a' * 40, 'b' * 64, 'c' * 64
        with tempfile.TemporaryDirectory() as tmp, patch.object(verify_switch, 'check_report') as report:
            log = Path(tmp) / 'fast'
            log.write_text(f'PASS 1s · cases 1s\nnote: compiler: kova sha256={binary} source={sha} '
                           f'runtime={assets} assets={assets}\nnote: runner: cases sha256={assets}\n')
            verify_switch.defaults(sha, log)
            self.assertEqual(report.call_args.args[1:], (sha, binary, 'development'))
            with self.assertRaisesRegex(ValueError, 'wrong fast compiler source'):
                verify_switch.defaults('d' * 40, log)

    def test_local_missing_seed_never_selects_reference(self):
        self.enterContext(patch.object(seed_build, 'toolchain', return_value={}))
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp, GITHUB_ACTIONS=''):
            self.assertEqual(seed_build.main_builder()['manifest'], seed_build.PIN)
            with self.assertRaisesRegex(ValueError, f'seeds/{seed_build.PIN}'):
                seed_build.location()
            os.environ['GITHUB_ACTIONS'] = 'true'
            self.assertEqual(seed_build.main_builder(), dict(manifest=seed_build.PUBLIC_PIN, archive=seed_build.PUBLIC_ARCHIVE))
            with self.assertRaisesRegex(ValueError, seed_build.PUBLIC_PIN):
                seed_build.location(seed_build.PUBLIC_PIN)
