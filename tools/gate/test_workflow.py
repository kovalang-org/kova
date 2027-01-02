"""The workflow's side of a hosted run: the jobs a run starts, a branch checked as main, the job summary and the
commit status."""

import io
import json
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import batch
import workflow
from workflow import commit_statuses, keep, red_lanes, summary

# Each runner tests.yml names, as the machine batch.not_here asks about: its target and page size.
RUNNERS = {'ubuntu-24.04': ('linux-x86_64', 4096), 'ubuntu-24.04-arm': ('linux-arm64', 4096),
           'macos-26': ('macos-arm64', 16384)}
JOB_NAMES = {'ubuntu-24.04': 'x86-64 Linux', 'ubuntu-24.04-arm': 'arm64 Linux', 'macos-26': 'arm64 macOS'}
WORKFLOWS = workflow.ROOT / '.github/workflows'


def matrix_rule():
    """tests.yml's matrix rule as (test of `only`, runners) terms, the first that holds wins, and its job-name lookup.
    A term of another shape fails: the rule stays in one this test reads."""
    text = (workflow.ROOT / '.github/workflows/tests.yml').read_text()
    names = re.search(r"^ +\$\{\{ fromJSON\('(\{.*\})'\)\[matrix\.runner\] \}\}$", text, re.M)
    rule = re.search(r'^ +runner: >-\n +\$\{\{ fromJSON\((.*?)\) \}\}$', text, re.M | re.S)
    assert names and rule, 'tests.yml: no job-name lookup or matrix rule'
    runners = r"'(\[[^']*\])'"
    def outside(m):
        lanes = set(json.loads(m[1]))
        return lambda only: bool(only) and only not in lanes

    shapes = {rf"startsWith\(inputs\.only, '([^']+)'\) && {runners}": lambda m: lambda only: only.startswith(m[1]),
              rf"inputs\.only && !contains\(fromJSON\({runners}\), inputs\.only\) && {runners}": outside,
              runners: lambda m: lambda only: True}
    terms = []
    for term in (' '.join(t.split()) for t in rule[1].split('||')):
        found = [(m, make) for shape, make in shapes.items() if (m := re.fullmatch(shape, term))]
        assert found, f'tests.yml: a matrix term of a shape this test does not read: {term}'
        m, make = found[0]
        terms.append((make(m), json.loads(m[m.re.groups])))  # the runners: the last group
    return terms, json.loads(names[1])


class AsMain(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp'))
        self.root = Path(tmp)
        self.git('init', '--quiet', '--initial-branch=main')
        self.git('commit', '--quiet', '--allow-empty', '-m', 'one')
        self.first = self.git('rev-parse', 'HEAD')
        self.git('switch', '--quiet', '-c', 'fix')
        self.git('commit', '--quiet', '--allow-empty', '-m', 'two')

    def git(self, *argv):
        return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', *argv], cwd=self.root,
                              check=True, capture_output=True, text=True).stdout.strip()

    def as_main(self, env):
        with patch.dict('os.environ', env, clear=True):
            workflow.as_main(self.root)

    def test_a_job_on_another_branch_checks_its_commit_as_main(self):
        self.as_main({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/main'})
        self.assertEqual(self.git('rev-parse', 'main'), self.first)
        self.git('branch', '--delete', '--force', 'main')  # as a job's checkout of `fix` has no main
        self.as_main({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/fix'})
        self.assertEqual(self.git('rev-parse', 'main'), self.git('rev-parse', 'HEAD'))

    def test_restore_only_an_ancestral_whole_green(self):
        ref = 'refs/kova-test/main-green'
        second = self.git('rev-parse', 'HEAD')
        with patch.object(workflow, 'ROOT', self.root):
            workflow.restore_green('main', second, self.first)
            workflow.restore_green('main', 'HEAD', second)
            self.assertEqual(self.git('for-each-ref', ref), '')
            workflow.restore_green('main', self.first, second)
            self.assertEqual(self.git('rev-parse', ref), self.first)

    def test_never_moves_a_main_nor_runs_outside_a_job(self):
        detached = ['switch', '--quiet', '--detach', 'main']
        for env, checkout in [({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/fix'}, []),
                              ({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/tags/v1'}, detached),
                              ({'GITHUB_REF': 'refs/heads/fix'}, []),
                              ({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': ''}, []),
                              ({'GITHUB_REF': 'refs/heads/main'}, []),
                              ({}, [])]:
            with self.subTest(env=env, checkout=checkout):
                if checkout:
                    self.git(*checkout)
                    self.git('commit', '--quiet', '--allow-empty', '-m', 'three')
                with self.assertRaises(SystemExit):
                    self.as_main(env)
                self.assertEqual(self.git('rev-parse', 'main'), self.first)


class Setup(unittest.TestCase):
    def test_probes_override_the_images_old_ndk(self):
        import build_android
        sdk = self.enterContext(TemporaryDirectory())
        ndk = Path(sdk) / 'ndk' / build_android.NDK_REVISION
        with (patch.dict('os.environ', ANDROID_HOME=sdk, ANDROID_NDK_HOME='/old', ANDROID_NDK_ROOT='/old'),
              patch.object(build_android.platform, 'system', return_value='Linux'), patch.object(workflow, 'output') as output):
            with self.assertRaisesRegex(SystemExit, re.escape(str(ndk))):
                workflow.select_ndk()
            tools = ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin'
            tools.mkdir(parents=True)
            (tools.parent / 'sysroot/usr/include').mkdir(parents=True)
            for name in ('clang', 'llvm-ar', 'ld.lld'):
                (tools / name).touch(mode=0o755)
            properties = ndk / 'source.properties'
            properties.write_text('Pkg.Revision = 29.0.0\n')
            with self.assertRaisesRegex(SystemExit, re.escape(str(ndk))):
                workflow.select_ndk()
            output.assert_not_called()
            properties.write_text(f'Pkg.Revision = {build_android.NDK_REVISION}\n')
            workflow.select_ndk()
            self.assertEqual(workflow.os.environ['ANDROID_NDK_HOME'], str(ndk))
            for key in ('ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT'):
                output.assert_any_call('GITHUB_ENV', f'{key}={ndk}')

    def test_arm64_jobs_fetch_their_own_seed_and_no_zig(self):
        import seed_build

        def unpack(url, digest, dest):
            dest.mkdir()
            return True

        for target in ('linux-arm64', 'macos-arm64'):
            pin = seed_build.PUBLIC[target]
            with (self.subTest(target=target), TemporaryDirectory() as tmp,
                  patch.dict('os.environ', TIER='main', SHARD='', GREEN='', ONLY=target, USER='runner', HOME=tmp),
                  patch.object(workflow, 'as_main'), patch.object(workflow, 'host_target', return_value=target),
                  patch.object(workflow, 'output'), patch('subprocess.run'), patch.object(workflow, 'zig') as zig,
                  patch.object(workflow, 'install_go'), patch.object(workflow, 'install_emscripten'),
                  patch.object(workflow, 'fetch', side_effect=unpack) as fetch,
                  patch.object(seed_build.seed, 'verify', return_value={'source': pin.source}) as verify):
                workflow.setup('/tools')
                url, archive, dest = fetch.call_args.args
                self.assertTrue(url.endswith(f'/bootstrap-seed-{target}-{pin.source[:9]}/kova-bootstrap-{target}.tar.gz'))
                self.assertEqual(archive, pin.archive)
                verify.assert_called_once_with(dest, pin.manifest)
                zig.assert_not_called()

    def test_bad_offline_seed_is_rejected_before_unpacking(self):
        import seed_build
        with (TemporaryDirectory() as tmp, patch.dict('os.environ', HOME=tmp),
              patch.object(workflow, 'host_target', return_value='linux-x86_64')):
            archive = Path(tmp).resolve() / 'local.tar.gz'
            archive.write_bytes(b'not the pinned archive')

            def download(args, **options):
                self.assertEqual(args[0], 'curl')  # tar must never run
                self.assertEqual(args[-1], archive.as_uri())
                Path(args[-2]).write_bytes(archive.read_bytes())
                return subprocess.CompletedProcess(args, 0, '000')

            with patch('subprocess.run', download), self.assertRaisesRegex(SystemExit, 'could not verify bootstrap seed'):
                workflow.install_seed(archive)
            self.assertFalse((Path(tmp) / '.local/share/kova/seeds' / seed_build.PUBLIC['linux-x86_64'].manifest).exists())

    def test_runtime_conformance_uses_only_c_tools(self):
        for host in workflow.PLATFORMS:
            with (self.subTest(host=host), patch.dict('os.environ', ONLY='runtime-conformance', GREEN='', USER='runner'),
                  patch.object(workflow, 'as_main'), patch.object(workflow, 'host_target', return_value=host),
                  patch.object(workflow, 'output'), patch('subprocess.run'), patch.object(workflow, 'zig') as zig,
                  patch.object(workflow, 'fetch') as fetch, patch.object(workflow, 'install_seed') as install):
                workflow.setup('/tools')
                zig.assert_not_called()
                install.assert_not_called()
                fetch.assert_not_called()

    def test_bootstrap_installs_the_seed_without_zig(self):
        with (patch.dict('os.environ', TIER='main', SHARD='bootstrap', GREEN='', ONLY='', USER='runner'),
              patch.object(workflow, 'as_main'), patch.object(workflow, 'host_target', return_value='linux-x86_64'),
              patch.object(workflow, 'output'), patch('subprocess.run'), patch.object(workflow, 'zig') as zig,
              patch.object(workflow, 'fetch') as fetch, patch.object(workflow, 'install_seed') as install):
            workflow.setup('/tools')
            install.assert_called_once_with()
            zig.assert_not_called()
            fetch.assert_not_called()

    def test_archive_cases_need_go_and_linux_delegation_but_no_zig_or_seed(self):
        self.assertIn('workflow.py archive-setup', (WORKFLOWS / 'release.yml').read_text())
        with (patch.dict('os.environ', clear=True, USER='runner'), patch.object(workflow, 'as_main'),
              patch.object(workflow.sys, 'platform', 'linux'),
              patch.object(workflow, 'host_target') as host, patch.object(workflow, 'output') as output,
              patch('subprocess.run'), patch.object(workflow, 'zig') as zig, patch.object(workflow, 'fetch') as fetch,
              patch.object(workflow, 'install_seed') as install):
            host.return_value = 'linux-x86_64'
            self.assertEqual(workflow.main(['archive-setup', '/tools']), 0)
            zig.assert_not_called()
            install.assert_not_called()
            fetch.assert_called_once()
            self.assertIn('DBUS_SESSION_BUS_ADDRESS=', str(output.call_args_list))
            host.return_value = 'linux-arm64'
            workflow.main(['archive-setup', '/tools'])
            zig.assert_not_called()
            install.assert_not_called()
            self.assertEqual(fetch.call_count, 2)
            host.return_value = 'macos-arm64'
            with patch.object(workflow.sys, 'platform', 'darwin'):
                workflow.main(['archive-setup', '/tools'])
            zig.assert_not_called()
            install.assert_not_called()
            self.assertEqual(fetch.call_count, 3)

    def test_no_run_installs_zig(self):
        lanes = sorted({*batch.available_lanes('main'), *batch.available_lanes('full'), 'android-x86_64'} - set(workflow.NO_JOB))
        for host in ('linux-x86_64', 'linux-arm64', 'macos-arm64'):
            for tier, only in [('main', ''), ('full', ''), *(('full', lane) for lane in lanes)]:
                with (self.subTest(host=host, tier=tier, only=only),
                      patch.dict('os.environ', TIER=tier, ONLY=only, SHARD='', GREEN='', USER='runner'),
                      patch.object(workflow, 'as_main'), patch.object(workflow, 'host_target', return_value=host),
                      patch.object(workflow, 'output'), patch('subprocess.run'),
                      patch.object(workflow, 'zig') as zig, patch.object(workflow, 'fetch'),
                      patch.object(workflow, 'select_ndk') as ndk,
                      patch.object(workflow, 'install_emscripten'), patch.object(workflow, 'install_seed') as install):
                    workflow.setup('/tools')
                    self.assertEqual(install.called, only not in batch.COMPILER_FREE)
                    self.assertEqual(ndk.called, host == 'linux-x86_64' and only in (
                        '', 'native-probes', 'facts-probes', 'android-x86_64'))
                    zig.assert_not_called()

    def test_each_machine_gets_the_other_system_s_kits(self):
        text = (WORKFLOWS / 'tests.yml').read_text()
        kits = text.split('\n  linux-kits:\n', 1)[1].split('\n  tests:\n', 1)[0]
        lanes = {'macos-arm64', *batch.EVERY_MACHINE} - batch.COMPILER_FREE  # the Mac's, but those without a compiler
        self.assertEqual(set(json.loads(re.search(r"fromJSON\('(\[.*?\])'\)", kits)[1])), lanes)
        self.assertIn('tools/release/linux_kits.py', kits)
        # Failed kits leave the other machines' jobs running; the Mac's stops at the missing download.
        # So does a missing Darwin job, on Linux too.
        self.assertIn("needs: [darwin-cached, darwin, linux-kits]\n", text)
        self.assertRegex(text, r"the run isn.t green\.\n    if: \$\{\{ !cancelled\(\) && !\(inputs.tier == 'full' && inputs.only == 'android-x86_64'\) && !startsWith\(inputs\.only, 'windows-'\) \}\}\n")
        self.assertIn("if: runner.os == 'macOS' && needs.linux-kits.result != 'skipped'", text)
        self.assertIn('LINUX_KITS: ${{ needs.linux-kits.outputs.sha256 }}', text)
        # The Linux job fetches Darwin's in both tiers.
        self.assertIn("if: runner.os == 'Linux' && github.job != 'prepare' && "
                      '(needs.darwin-cached.outputs.manifest || needs.darwin.outputs.manifest)', text)
        # One entry, saved on the Mac and restored on Linux: the path is part of its identity, not only the key.
        restore, save = (re.search(rf'uses: actions/cache/{verb}@(.*)\n        with:\n((?: {{10}}.*\n)+)', text)
                         for verb in ('restore', 'save'))
        self.assertEqual(restore[1], save[1])
        self.assertEqual(restore[2].replace('steps.key.outputs.key', 'needs.darwin-cached.outputs.key'), save[2])
        self.assertIn('enableCrossOsArchive: true\n', save[2])
        self.assertIn('      key: ${{ steps.key.outputs.key }}\n', text)
        without = sorted(batch.COMPILER_FREE)
        self.assertIn(f"!startsWith(inputs.only, 'windows-') && !contains(fromJSON('{json.dumps(without, separators=(',', ':'))}'), inputs.only)", text)

    def test_external_zig_job_only_receives_explicit_single_lane_exports(self):
        workflow_text = (WORKFLOWS / 'tests.yml').read_text()
        producer, consumer = workflow_text.split('\n  zig-interop:\n')
        self.assertIn("if: ${{ !cancelled() && inputs.zig_interop && needs.tests.result == 'success' }}", consumer)
        self.assertIn('needs: tests', consumer)
        self.assertIn('MANIFEST: ${{ needs.tests.outputs.manifest }}', consumer)
        self.assertIn('ref: ${{ needs.tests.outputs.source }}', consumer)
        self.assertIn('runs-on: ${{ needs.tests.outputs.machine }}', consumer)
        start = producer.index('if [[ "$INTEROP"')
        script = producer[start:producer.index('unset SPLIT', start)] + 'echo "${KOVA_ZIG_EXPORT:-none}"'
        for lane in ('native-probes', 'facts-probes', 'linux-arm64', 'macos-arm64', '', 'cases'):
            for enabled in ('false', 'true'):
                env = dict(INTEROP=enabled, TIER='full', ONLY=lane, RUNNER_TEMP='/output')
                ran = subprocess.run(['bash', '-ec', script], env=env, text=True, capture_output=True)
                if enabled == 'true' and lane in ('', 'cases'):
                    self.assertNotEqual(ran.returncode, 0)
                else:
                    self.assertEqual(ran.returncode, 0, ran.stderr)
                    self.assertEqual(ran.stdout.strip(), '/output/interop' if enabled == 'true' else 'none')

    def test_the_suites_files_are_kept_with_the_go_the_mac_runs_them_with(self):
        text = (WORKFLOWS / 'tests.yml').read_text()
        self.assertEqual(re.search(r"GOTOOLCHAIN: .*'(go[\d.]+)'", text)[1],
                         workflow.target_cases.NATIVE['macos-arm64'].tls_env['GOTOOLCHAIN'])
        # Every pin is in the file whose hash is the key.
        suites = workflow.ROOT / 'tools/tls_suites'
        self.assertEqual([path.name for path in sorted(suites.glob('*.sh')) if re.search(r'\b[0-9a-f]{40,}\b', path.read_text())],
                         ['fetch.sh'])

    def test_native_tls_still_installs_go(self):
        with (patch.dict('os.environ', TIER='full', ONLY='tls-suites', SHARD='', GREEN='', USER='runner'),
              patch.object(workflow, 'as_main'), patch('subprocess.run'),
              patch.object(workflow, 'host_target', return_value='linux-x86_64'),
              patch.object(workflow, 'output'), patch.object(workflow, 'zig') as zig,
              patch.object(workflow, 'install_seed') as seed, patch.object(workflow, 'install_go') as go):
            workflow.setup('/tools')
            seed.assert_called_once_with()
            go.assert_called_once_with(Path('/tools'))
            zig.assert_not_called()

    def test_a_run_of_a_lane_no_job_runs_fails_every_job_before_it_installs_anything(self):
        with (patch.dict('os.environ', {'ONLY': 'linux-arm64-16k'}), patch('subprocess.run') as run,
              self.assertRaisesRegex(SystemExit, 'no job of this workflow runs linux-arm64-16k')):
            workflow.setup('/missing')
        run.assert_not_called()


class Matrix(unittest.TestCase):
    """tests.yml starts a run of one lane on every machine that runs it (batch.not_here), and only there: a lane on a
    job whose machine leaves it to another fails there, but one machine left out would pass with its share unrun."""

    def started(self, only):
        return next(runners for holds, runners in matrix_rule()[0] if holds(only))

    def machines(self, lane):
        tc, runs = batch.target_cases(), set()
        for runner, (target, pages) in RUNNERS.items():
            with (patch.multiple(tc, host_target=lambda target=target: target,
                                 IN_PLACE_LANE=tc.in_place_lane(target, pages)),
                  patch.dict('os.environ', KOVA_REMOTE_HOST='')):
                if batch.not_here(lane) is None:
                    runs.add(runner)
        return runs

    def test_a_whole_run_starts_every_job_under_its_name(self):
        terms, names = matrix_rule()
        self.assertEqual(names, JOB_NAMES)  # release.yml's gate and the run's page show these
        # and the commit statuses' contexts name the jobs the same way
        self.assertEqual({runner: workflow.JOBS[target] for runner, (target, _) in RUNNERS.items()}, JOB_NAMES)
        self.assertEqual(self.started(''), list(RUNNERS))  # no `only`, by dispatch or release.yml's call
        self.assertLessEqual({runner for _, runners in terms for runner in runners}, set(names))

    def test_worker_downloads_and_unpack_match_setup(self):
        text = (WORKFLOWS / 'tests.yml').read_text()
        self.assertIn('name: install-bootstrap', text)
        run = text.split('if [[ "$GITHUB_JOB" == workers ]]; then', 1)[1].split('export -n SHARD', 1)[0]
        script = 'tar() { echo "$3"; }; zig() { :; }; if true; then' + run
        for shard in batch.WORKERS:
            with (self.subTest(shard=shard), patch.dict('os.environ', TIER='main', SHARD=shard, GREEN='', ONLY='', USER='runner'),
                  patch.object(workflow, 'as_main'), patch.object(workflow, 'host_target', return_value='linux-x86_64'),
                  patch.object(workflow, 'output'), patch('subprocess.run'), patch.object(workflow, 'zig') as zig,
                  patch.object(workflow, 'install_go') as go, patch.object(workflow, 'install_seed') as seed,
                  patch.object(workflow, 'install_node') as node, patch.object(workflow, 'select_ndk') as ndk,
                  patch.object(workflow, 'install_emscripten') as emscripten):
                workflow.setup('/tools')
                self.assertEqual(emscripten.called, shard == 'probes')
                self.assertEqual(node.called, shard == 'probes')
                self.assertEqual(ndk.called, shard == 'probes')
                seed.assert_not_called()
                zig.assert_not_called()
                self.assertEqual(go.called, shard == 'suites')
            env = dict(SHARD=shard, RUNNER_TEMP='/inputs')
            result = subprocess.run(['bash', '-ec', script], env=env, capture_output=True, text=True)
            self.assertIn('requires a PATH without Zig', result.stderr)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ['/inputs/bootstrap.tar.zst', 'zig'])  # what command -v found

    def test_queue_and_shards(self):
        text = (WORKFLOWS / 'tests.yml').read_text()
        self.assertEqual(re.findall(r'^ *concurrency:', text, re.M), ['concurrency:'])
        self.assertIn('group: tests-${{ inputs.tick && inputs.tier || github.run_id }}', text)
        self.assertIn('cancel-in-progress: false', text)
        parts = re.findall(r'^ +shard: \[([^\]]+)\]', text, re.M)
        self.assertEqual(parts[0].split(', '), ['bootstrap'])
        self.assertCountEqual(', '.join(parts).split(', '), batch.SHARDS)
        workers = text.split('\n  workers:\n', 1)[1]
        self.assertTrue(workers.startswith('    needs: [prepare, darwin-cached, darwin]\n'))
        self.assertIn("    if: ${{ !cancelled() && needs.prepare.result == 'success' }}\n", workers)
        self.assertIn('DARWIN_MANIFEST: ${{ needs.darwin-cached.outputs.manifest || needs.darwin.outputs.manifest }}', text)
        split = "inputs.tier != '' && !inputs.only"  # no tier input on release.yml's call
        self.assertIn('SPLIT: ${{ ' + split + ' }}', text)
        self.assertIn("runner: ${{ " + split + " && 'ubuntu-24.04' || 'none' }}", text)
        self.assertIn('  prepare:\n    if: ' + split + '\n', text)
        self.assertIn('SPLIT: ${{ !inputs.only }}', (WORKFLOWS / 'windows.yml').read_text())
        for tier in ('main', 'full'):
            for shard in batch.SHARDS:
                with patch.dict('os.environ', SHARD=shard, SPLIT='true'):
                    rows = commit_statuses(True, tier=tier, platform='linux-x86_64', result='pass')
                    self.assertEqual(rows[0][0], f'{tier} / x86-64 Linux / {shard}')
                    self.assertEqual(workflow.artifact_output(tier, 'sha'), f'name={tier}-sha-{shard}')
                    started = commit_statuses(False, tier=tier, platform='linux-x86_64')
                    self.assertEqual(len(started), len(batch.SHARDS) + (5 if tier == 'full' else 2))
                    self.assertEqual(started[-1][0], rows[0][0])

    def test_a_lane_starts_the_jobs_whose_machines_run_it(self):
        for lane in dict.fromkeys(batch.available_lanes('main') + batch.available_lanes('full')):
            with self.subTest(lane):
                started, machines = self.started(lane), self.machines(lane)
                self.assertEqual(len(started), len(set(started)))
                if machines:
                    self.assertEqual(set(started), machines)
                else:  # setup refuses it on the job it starts
                    self.assertIn(lane, workflow.NO_JOB)
                    self.assertTrue(started)
        self.assertTrue(self.started('no-such-lane'))  # where test.py refuses it

    def test_windows_in_full_or_by_name(self):
        caller = (WORKFLOWS / 'tests.yml').read_text().split('\n  windows:\n')[1]
        self.assertIn("(!inputs.only && inputs.tier == 'full') || startsWith(inputs.only, 'windows-')", caller)
        self.assertIn('fail-fast: false', caller)
        self.assertIn('["windows-x86_64","windows-arm64"]', caller)
        self.assertIn('target: ${{ matrix.target }}', caller)
        windows = (WORKFLOWS / 'windows.yml').read_text()
        jobs = re.split(r'^  ([\w-]+):\n', windows.split('\njobs:\n', 1)[1], flags=re.M)
        jobs = dict(zip(jobs[1::2], jobs[2::2]))
        for name in ['windows-runtime', 'windows-cases', 'windows-compiler', 'windows-bootstrap']:
            self.assertIn('!inputs.only', jobs[name])
            self.assertIn(f"inputs.only == '{name}'", jobs[name])
        for name in ('windows-runtime', 'windows-cases'):
            self.assertIn('inputs.only == inputs.target', jobs[name])
            self.assertIn('target: ${{ inputs.target }}', jobs[name])
        programs = (WORKFLOWS / 'windows-programs.yml').read_text()
        self.assertIn("inputs.target == 'windows-arm64' && 'windows-11-arm' || 'windows-2025'", programs)
        self.assertIn('PROGRAMS: ${{ inputs.target }}-${{ inputs.shard }}', programs)
        self.assertEqual(programs.count('--target="$ONLY"'), 2)
        for name in ('windows-compiler', 'windows-bootstrap', 'windows-check'):
            self.assertIn('name: ${{ inputs.target }}-compiler', jobs[name])
        for name in ('windows-bootstrap', 'windows-check'):
            self.assertIn("inputs.target == 'windows-arm64' && 'windows-11-arm' || 'windows-2025'", jobs[name])
        self.assertEqual(jobs['windows-compiler'].count('--target="$WINDOWS_TARGET"'), 2)
        self.assertIn('--target="$env:WINDOWS_TARGET"', jobs['windows-bootstrap'])
        self.assertIn("inputs.only == 'windows-bootstrap'", jobs['windows-compiler'])
        self.assertIn("inputs.only == 'windows-compiler'", jobs['windows-check'])
        self.assertIn('    needs: windows-compiler\n', jobs['windows-check'])
        self.assertIn('    needs: [windows-source, windows-compiler]', jobs['windows-bootstrap'])
        self.assertIn('if: always()', jobs['windows-report'])
        self.assertIn('kova-out/C/kova.exe "$env:RUNNER_TEMP" --sample', jobs['windows-bootstrap'])
        self.assertIn('    needs: [windows-runtime, windows-cases, windows-compiler, windows-check, windows-bootstrap]', jobs['windows-report'])
        self.assertIn('fail-fast: false', jobs['windows-cases'])
        self.assertIn('["1","2","3","4"]', jobs['windows-cases'])


class Summary(unittest.TestCase):
    def test_windows_requires_each_selected_job_even_if_its_build_failed(self):
        jobs = {'windows-runtime': 'success', 'windows-cases': 'failure',
                'windows-compiler': 'success', 'windows-check': 'cancelled'}
        for target in workflow.WINDOWS:
            for only, red in [('', ['windows-bootstrap', 'windows-cases', 'windows-compiler']),
                              ('windows-bootstrap', ['windows-bootstrap']), ('windows-compiler', ['windows-compiler']),
                              ('windows-runtime', []), ('windows-cases', ['windows-cases']), (target, ['windows-cases'])]:
                with self.subTest(target=target, only=only), TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    subprocess.run(['git', 'init', '-q', tmp], check=True)
                    env = dict(TIER='full', ONLY=only, GITHUB_SHA='a' * 40, AT='', GITHUB_OUTPUT=str(root / 'output'),
                               GITHUB_STEP_SUMMARY=str(root / 'summary'),
                               WINDOWS_TARGET=target,
                               WINDOWS_JOBS=json.dumps({key: dict(result=value) for key, value in jobs.items()}))
                    with patch.object(workflow, 'ROOT', root), patch.dict('os.environ', env):
                        self.assertEqual(workflow.windows(root / 'report'), int(bool(red)))
                    self.assertEqual(red_lanes(json.loads((root / 'report/verdicts.json').read_text())), red)
                    self.assertEqual((root / 'report/result').read_text().strip(), 'fail' if red else 'pass')

    def test_the_lane_table_and_the_sections_of_the_lanes_that_did_not_pass(self):
        report = ('# Native test report\n\n| Lane | Verdict |\n| cases | FAIL |\n\n## Verdict lines\n\n'
                  '### bench: skip\n- not triggered\n\n### cases: FAIL\n- exit 1\n\n### core: incomplete\n- stopped\n\n'
                  '### difftest: pass\n- exit 0\n')
        red = red_lanes({'lanes': {'bench': ['skip', None], 'cases': ['FAIL', 3.0], 'core': ['incomplete', 1.0],
                                   'difftest': ['pass', 2.0]}})
        self.assertEqual(red, ['cases', 'core'])
        self.assertEqual(summary(report, red), '# Native test report\n\n| Lane | Verdict |\n| cases | FAIL |\n'
                                               '\n### cases: FAIL\n- exit 1\n\n### core: incomplete\n- stopped\n')

    def test_the_artifact_keeps_the_report_and_the_logs_of_the_lanes_that_did_not_pass(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            folder, out = Path(tmp) / 'sha', Path(tmp) / 'out'
            for lane in (*batch.CASE_LANES, 'core-lox', 'difftest', 'facts', 'facts-matrix', 'facts-value', 'hand-probes', 'matrix', 'native-accept-dev'):
                (folder / 'runs/run-1' / lane).mkdir(parents=True)
                (folder / 'runs/run-1' / lane / 'run.log').write_text(lane)
            (folder / 'verdicts.json').write_text(json.dumps(
                {'receipts': 'runs/run-1', 'lanes': {'cases': ['FAIL', 1.0], 'difftest': ['pass', 1.0],
                                                    'facts-value': ['pass', 1.0], 'native-accept-dev': ['pass', 1.0], 'release-compile': ['pass', 1.0]}}))
            receipts = folder / 'runs/run-1/core-acceptance/receipts'
            receipts.mkdir(parents=True)
            (receipts / 'acceptance.jsonl').touch()
            (receipts / 'work').touch()
            for name in ('REPORT.md', 'plan.json', 'result'):
                (folder / name).write_text(name)
            self.assertEqual(keep(folder, out), ['cases'])
            self.assertEqual(sorted(str(p.relative_to(out)) for p in out.rglob('*') if p.is_file()),
                             ['REPORT.md', 'plan.json', 'result', 'runs/run-1/cases-diagnostics/run.log', 'runs/run-1/cases/run.log',
                              'runs/run-1/checking-heap/run.log', 'runs/run-1/core-acceptance/receipts/acceptance.jsonl',
                              'runs/run-1/core-lox/run.log', 'runs/run-1/facts-matrix/run.log', 'runs/run-1/facts-value/run.log', 'runs/run-1/facts/run.log', 'runs/run-1/hand-probes/run.log', 'runs/run-1/matrix/run.log', 'runs/run-1/native-accept-dev/run.log', 'runs/run-1/release-compile/run.log',
                              'runs/run-1/sanitized-runtime/run.log', 'runs/run-1/written-static/run.log', 'verdicts.json'])

    def test_no_two_jobs_of_a_run_name_their_reports_alike(self):
        sha = 'a' * 40
        lane_only = f'{sha}-runtime-conformance'
        for lane, folder, name in ((None, sha, f'main-{sha}'), (None, lane_only, f'main-{lane_only}'),
                                   ('macos-arm64', f'{sha}-macos-arm64', f'main-{sha}-macos-arm64'),
                                   ('macos-arm64', lane_only, f'main-{lane_only}-macos-arm64')):
            with self.subTest(lane=lane, folder=folder), patch.object(workflow.target_cases, 'IN_PLACE_LANE', lane):
                self.assertEqual(workflow.artifact('main', folder), name)


class CommitStatus(unittest.TestCase):
    """A whole run's jobs mark the commit they tested, so that it shows ✓ only once all of them passed; a run of one
    lane marks nothing."""

    MAC = 'main / arm64 macOS'
    OTHERS = ['main / x86-64 Linux', 'main / arm64 Linux']

    def end(self, **job):
        (status,) = commit_statuses(True, tier='main', platform='macos-arm64', **job)
        return status

    def test_a_job_starting_marks_the_others_that_have_no_status_yet_as_waiting(self):
        def start(posted):
            return commit_statuses(False, tier='main', platform='macos-arm64', posted=posted)
        running = (self.MAC, 'pending', 'running')
        # the first job to start: the others wait for their machines, and its own comes last
        self.assertEqual(start(set()), [(context, 'pending', workflow.WAITING) for context in self.OTHERS] + [running])
        # a later one never posts over a status there, whatever its state, nor over another tier's
        self.assertEqual(start({self.OTHERS[0], 'full / arm64 Linux'}),
                         [(self.OTHERS[1], 'pending', workflow.WAITING), running])
        self.assertEqual(start(set(self.OTHERS)), [running])
        # its own old verdict (a rerun of the job) is replaced
        self.assertEqual(start({self.MAC, *self.OTHERS}), [running])
        self.assertEqual(start(None), [running])  # statuses past one page: none read as missing
        # A Windows job may start first. No job will finish an unsharded Linux status.
        with patch.dict('os.environ', SPLIT='true'):
            started = commit_statuses(False, tier='full', platform='windows-arm64')
            self.assertCountEqual([context for context, _, _ in started],
                                  ['full / arm64 Linux', 'full / arm64 macOS', 'full / x86-64 Windows',
                                   'full / arm64 Windows', 'full / x86-64 Android', *(f'full / x86-64 Linux / {s}' for s in batch.SHARDS)])

    def test_a_scheduled_main_has_no_macos_job_and_marks_none(self):
        text = (WORKFLOWS / 'tests.yml').read_text()
        scheduled = "${{ inputs.tick && inputs.tier == 'main'"
        self.assertIn(f'  NO_MAC: {scheduled} }}}}\n', text)
        self.assertIn(f"          - runner: {scheduled} && 'macos-26' || 'none' }}}}\n", text)
        with patch.dict('os.environ', NO_MAC='true'):
            self.assertEqual([context for context, _, _ in commit_statuses(False, tier='main', platform='linux-arm64')],
                             ['main / x86-64 Linux', 'main / arm64 Linux'])

    def test_a_job_ending_posts_its_verdict(self):
        self.assertEqual(self.end(result='pass', job_status='success'), (self.MAC, 'success', 'passed'))
        self.assertEqual(self.end(result='FAIL', red=['cases', 'core'], job_status='failure'),
                         (self.MAC, 'failure', 'failed: cases, core'))
        self.assertEqual(self.end(result='FAIL', job_status='failure')[1:], ('failure', 'failed; see the run'))
        # The tier's verdict stands, whatever happened to the job after it.
        self.assertEqual(self.end(result='pass', job_status='cancelled')[1], 'success')

    def test_a_job_ending_without_a_verdict_is_an_error_naming_why(self):
        self.assertEqual(self.end(job_status='cancelled'), (self.MAC, 'error', 'no verdict: cancelled or timed out'))
        self.assertEqual(self.end(job_status='failure', setup='failure')[2], 'no verdict: Host tools failed')
        self.assertEqual(self.end(job_status='failure', setup='success')[2],
                         'no verdict: tools/test.py wrote none; see the run')

    def test_the_failing_lanes_fit_the_description(self):
        red = [f'lane-number-{n:02}' for n in range(20)]
        text = self.end(result='FAIL', red=red)[2]
        self.assertLessEqual(len(text), workflow.DESCRIPTION_CHARS)
        named = text.removeprefix('failed: ').split(', ')
        self.assertEqual(named[:-1], red[:len(named) - 1])
        self.assertEqual(named[-1], f'+{len(red) - len(named) + 1} more')
        self.assertLessEqual(len(workflow.WAITING), workflow.DESCRIPTION_CHARS)

    def test_the_commit_tested_is_at_if_given(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t']
            subprocess.run([*git, 'init', '--quiet', tmp], check=True)
            for message in ('one', 'two'):
                subprocess.run([*git, 'commit', '--quiet', '--allow-empty', '-m', message], cwd=tmp, check=True)
            first = subprocess.check_output(['git', 'rev-parse', 'HEAD~1'], cwd=tmp, text=True).strip()
            with patch.object(workflow, 'ROOT', Path(tmp)):
                for at, sha in [('', 'head'), (first[:9], first), ('HEAD~1', first)]:
                    with patch.dict('os.environ', {'AT': at, 'GITHUB_SHA': 'head'}):
                        self.assertEqual(workflow.tested_commit(), sha)
                with patch.dict('os.environ', {'AT': 'no-such-commit'}), self.assertRaises(ValueError):
                    workflow.tested_commit()

    def post(self, phase, only='', fails=False, combined=None, **extra):
        """`workflow.py status PHASE` in a macOS job whose receipt folder says FAIL, with the commit's statuses
        `combined`: the requests made, its output."""
        env = {'TIER': 'main', 'ONLY': only, 'AT': '', 'GITHUB_SHA': 'abc123', 'GITHUB_API_URL': 'https://api',
               'GITHUB_SERVER_URL': 'https://server', 'GITHUB_REPOSITORY': 'o/r', 'GITHUB_RUN_ID': '7',
               'GITHUB_TOKEN': 'token', 'JOB_STATUS': 'failure', 'SETUP': 'success', **extra}
        combined = combined or {'total_count': 0, 'statuses': []}
        requests = []

        def urlopen(request, timeout):
            requests.append(request)
            if fails:
                raise OSError('down')
            answer = combined if request.get_method() == 'GET' else {}
            return io.BytesIO(json.dumps(answer).encode())
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            (Path(tmp) / 'result').write_text('FAIL\n')
            (Path(tmp) / 'verdicts.json').write_text(json.dumps({'lanes': {'macos-arm64': ['FAIL', 1.0]}}))
            with (patch.dict('os.environ', env), patch.object(workflow, 'receipt_folders', lambda tier: [Path(tmp)]),
                  patch.object(workflow, 'host_target', lambda: 'macos-arm64'), patch('time.sleep'),
                  patch('urllib.request.urlopen', urlopen), patch('builtins.print') as printed):
                self.assertEqual(workflow.status(phase), 0)
        return requests, ' '.join(str(call.args[0]) for call in printed.call_args_list)

    def test_the_status_is_posted_on_the_commit_with_the_workflows_token(self):
        (request,), _ = self.post('end')
        self.assertEqual((request.get_method(), request.full_url), ('POST', 'https://api/repos/o/r/statuses/abc123'))
        self.assertEqual(request.get_header('Authorization'), 'Bearer token')
        self.assertEqual(json.loads(request.data), {'state': 'failure', 'context': self.MAC,
                                                    'description': 'failed: macos-arm64',
                                                    'target_url': 'https://server/o/r/actions/runs/7'})

    def test_only_full_runs_the_android_device_and_reports_its_job_result(self):
        job = (WORKFLOWS / 'tests.yml').read_text().split('\n  android:\n', 1)[1]
        self.assertIn("if: inputs.tier == 'full' && (!inputs.only || inputs.only == 'android-x86_64')", job)
        for phase, outcome, state in [('start', '', 'pending'), ('end', 'success', 'success'),
                                      ('end', 'failure', 'failure'), ('end', 'cancelled', 'failure')]:
            requests, _ = self.post(phase, TIER='full', GITHUB_JOB='android', JOB_STATUS=outcome)
            posted = json.loads(requests[-1].data)
            self.assertEqual((posted['context'], posted['state']), ('full / x86-64 Android', state))

    def test_each_windows_target_starts_and_ends_its_own_status(self):
        for target, name in workflow.WINDOWS.items():
            for phase, state in [('start', 'pending'), ('end', 'failure')]:
                requests, _ = self.post(phase, TIER='full', WINDOWS_TARGET=target)
                posted = json.loads(requests[-1].data)
                self.assertEqual((posted['context'], posted['state']), (f'full / {name}', state))

    def test_a_start_reads_the_commits_statuses_once_then_posts(self):
        read, *posts = self.post('start', combined={'total_count': 1, 'statuses': [
            {'context': self.OTHERS[0], 'state': 'success'}]})[0]
        self.assertEqual((read.get_method(), read.full_url),
                         ('GET', 'https://api/repos/o/r/commits/abc123/status?per_page=100'))
        self.assertEqual([(json.loads(post.data)['context'], json.loads(post.data)['state']) for post in posts],
                         [(self.OTHERS[1], 'pending'), (self.MAC, 'pending')])
        # a page that doesn't hold every context: only its own
        _, *posts = self.post('start', combined={'total_count': 101, 'statuses': []})[0]
        self.assertEqual([json.loads(post.data)['context'] for post in posts], [self.MAC])

    def test_a_run_of_one_lane_posts_nothing(self):
        for phase in ('start', 'end'):
            self.assertEqual(self.post(phase, only='macos-arm64')[0], [])

    def test_a_status_not_posted_is_a_warning_never_a_failed_job(self):
        for phase in ('start', 'end'):
            requests, printed = self.post(phase, fails=True)
            self.assertEqual(len(requests), 2)  # tried again once, then nothing more
            self.assertIn('::warning::commit status not posted', printed)


class Permissions(unittest.TestCase):
    def test_release_builds_every_archive_from_the_kova_seed(self):
        release = (WORKFLOWS / 'release.yml').read_text()
        jobs = release.split('\njobs:\n')[1]
        self.assertNotIn('zig', jobs.lower())
        darwin, rest = jobs.split('\n  darwin:\n')[1].split('\n  linux-kits:\n')
        kits, build = rest.split('\n  check:\n')[0].split('\n  build:\n')
        self.assertIn('needs: [version, darwin, linux-kits]\n', build)
        self.assertIn('workflow.py seed\n', build)
        # Each transfer is checked against its producing job's output, not the artifact.
        self.assertIn('DARWIN_MANIFEST: ${{ needs.darwin.outputs.manifest }}', build)
        self.assertIn('tools/release/linux_kits.py --release', kits)
        self.assertIn('tools/release/linux.sh "$RUNNER_TEMP/release" "$RUNNER_TEMP/cross" "$DARWIN_MANIFEST" "$RUNNER_TEMP/cross/kits.tar.gz" "$KITS_SHA256"\n', build)
        self.assertIn('KITS_SHA256: ${{ needs.linux-kits.outputs.sha256 }}', build)
        self.assertIn('tools/release/macos.py "$RUNNER_TEMP/cross/kits.tar.gz" "$KITS_SHA256" "$RUNNER_TEMP/cross/ios.tar.gz" "$IOS_SHA256" "$RUNNER_TEMP/release"\n', build)
        self.assertIn('{ platform: macos-arm64, runner: macos-15 }', build)
        self.assertIn('sw_vers -productVersion', build)
        # The called tests.yml shares the run's artifacts, and the publisher takes every archive-*.
        shared = set(re.findall(r'^          name: (\S+)', (WORKFLOWS / 'tests.yml').read_text(), re.M))
        self.assertIn('tools/release/ios_kits.py', darwin)
        self.assertIn('IOS_SHA256: ${{ needs.darwin.outputs.ios }}', build)
        names = re.findall(r'^          name: (\S+)', darwin + kits, re.M)
        self.assertEqual(set(names), {'release-darwin', 'release-ios', 'release-linux-kits'})
        for name in names:
            self.assertTrue(name.startswith('release-') and name not in shared, name)
            self.assertIn(f"'{name}'", build)

    def test_windows_installs_the_matching_zip_after_checking_the_build_digest(self):
        release = (WORKFLOWS / 'release.yml').read_text()
        build, install = release.split('\n  windows-zip:\n')[1].split('\n  publish:\n')[0].split('\n  windows-install:\n')
        for target, runner in [('windows-arm64', 'windows-11-arm'), ('windows-x86_64', 'windows-2025')]:
            self.assertIn(f'target: {target}, runner: {runner}', build)
            self.assertIn(f'{target}: ${{{{ steps.zip.outputs.{target} }}}}', build)
        self.assertIn('strategy: &windows', build)
        self.assertIn('strategy: *windows', install)
        self.assertIn('runs-on: ${{ matrix.runner }}', install)
        self.assertIn('name: archive-${{ matrix.target }}', build)
        for job in (build, install):
            self.assertIn('--target="$TARGET"', job)

    def test_a_platform_without_an_archive_stops_the_release_but_no_other_check(self):
        release = (WORKFLOWS / 'release.yml').read_text()
        check, publish = release.split('\n  check:\n')[1].split('\n  publish:\n')
        self.assertIn("    if: ${{ !cancelled() && needs.build.result != 'skipped' }}\n", check)
        # No status function here: a job it needs, or one those need, that didn't succeed skips it.
        self.assertTrue(publish.startswith('    needs: [version, tests, build, check, windows-zip, windows-install]\n'
                                           "    if: ${{ !inputs.archives_only && github.repository == 'kovalang-org/kova' "
                                           "&& github.ref == 'refs/heads/main' }}\n"))
        platforms = sorted(re.findall(r'\{ platform: ([\w-]+),', release))
        self.assertEqual(len(platforms), 3)
        for platform in platforms + ['windows-arm64', 'windows-x86_64']:
            job, ext = ('windows-zip', 'zip') if platform.startswith('windows') else ('build', 'tar.gz')
            self.assertIn(f'needs.{job}.outputs.{platform}', check)
            self.assertIn(f'archive {platform} {ext} ', check)
        self.assertIn('sha256sum --strict --check SHA256SUMS', check)
        self.assertIn('python3 tools/release/publish.py "$VERSION" release/*', publish)

    def test_release_reports_are_kept_separately_from_published_archives(self):
        release = (WORKFLOWS / 'release.yml').read_text()
        check, publish = release.split('\n  check:\n')[1].split('\n  publish:\n')
        self.assertIn('CASE_REPORT: cases-${{ matrix.platform }}-${{ github.sha }}-${{ github.run_attempt }}', check)
        self.assertIn('id: cases\n        run: python3 tools/release/cases.py "$ARCHIVE" '
                      '--report "$RUNNER_TEMP/$CASE_REPORT.jsonl"', check)
        upload = check.split('uses: actions/upload-artifact@')[1].split('\n      - ')[0]
        self.assertRegex(upload, r'^[0-9a-f]{40} ')
        self.assertIn("!cancelled() && (steps.cases.outcome == 'success' || steps.cases.outcome == 'failure')", upload)
        self.assertIn('name: ${{ env.CASE_REPORT }}', upload)
        self.assertIn('path: ${{ runner.temp }}/${{ env.CASE_REPORT }}.jsonl', upload)
        self.assertIn('if-no-files-found: error', upload)
        self.assertIn('retention-days: 7', upload)
        self.assertIn("if: runner.os == 'macOS' && !cancelled()\n        run: python3 tools/runtime_conformance.py host", check)
        self.assertIn('pattern: archive-*\n', check)
        self.assertIn('      - *downloads\n      - *stage\n', publish)

    def test_nested_workflows_grant_only_what_the_next_one_asks(self):
        """A called workflow asking for more than its caller grants fails the release at its start."""
        def scopes(block):
            return dict(re.findall(r'^ +([a-z-]+): ([a-z]+)', block, re.M))

        for caller, called in [('release', 'tests'), ('tests', 'windows'), ('windows', 'windows-programs')]:
            text = (WORKFLOWS / f'{called}.yml').read_text()
            asked = scopes(re.search(r'^permissions:\n((?: +.*\n)+)', text, re.M)[1])
            expected = {'contents': 'read'}
            if called != 'windows-programs':
                expected['statuses'] = 'write'
            self.assertEqual(asked, expected)
            jobs = re.split(r'^  [\w-]+:\n', (WORKFLOWS / f'{caller}.yml').read_text().split('\njobs:\n')[1], flags=re.M)
            calls = [job for job in jobs if f'uses: ./.github/workflows/{called}.yml' in job]
            self.assertTrue(calls, caller)
            for call in calls:
                self.assertEqual(scopes(re.search(r'^    permissions:\n((?:      .*\n)+)', call, re.M)[1]), asked)


if __name__ == '__main__':
    unittest.main()
