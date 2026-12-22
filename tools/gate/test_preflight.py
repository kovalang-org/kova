"""Tests for host-tool and runtime prerequisites."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from batch import CASE_SHARDS, Gate
from preflight import check_tool_capabilities, required_tools


class Preflight(unittest.TestCase):
    def test_preflight_reports_all_missing_tools(self):
        absent = {'strace', 'readelf', 'stat', 'mkfifo', 'paste', 'seq'}
        with patch('preflight.shutil.which', side_effect=lambda name, **_: None if name in absent else '/bin/' + name):
            with self.assertRaisesRegex(ValueError, 'missing required host tools: readelf, stat, strace$'):
                required_tools({'tls_suites': False}, {})
            absent.difference_update({'strace', 'readelf', 'stat'})
            with self.assertRaisesRegex(ValueError, 'missing required host tools: mkfifo, paste, seq$'):
                required_tools({'tls_suites': True}, {})
            self.assertIn('strace', required_tools({'tls_suites': False}, {}))
            self.assertNotIn('strace', required_tools({'only': 'check-docs', 'tls_suites': False}, {}))

    def test_single_development_lanes_do_not_look_up_zig(self):
        def which(name, **_):
            self.assertNotEqual(name, 'zig')
            return '/bin/' + name

        cfg = dict(tier='main', compiler='development', tls_suites=False)
        with patch('preflight.shutil.which', which):
            for only in ('cases', 'cases-diagnostics', 'kova-check', 'difftest',
                         'check-docs', 'ownership-fuzz', 'value-fuzz'):
                self.assertIn('gcc', required_tools(dict(cfg, only=only), {}))
            for roles in (cfg, dict(tier='full', development_groups=['tls-suites'])):
                tools = required_tools(dict(roles, only='tls-suites', tls_suites=True), {})
                self.assertTrue({'go', 'openssl'} <= tools.keys())
            sweep = dict(tier='full', development_groups=['bench', 'core-lox', 'difftest', 'release-compile', 'native-probes', 'facts-probes'], tls_suites=False)
            for only in sweep['development_groups']:
                self.assertIn('gcc', required_tools(dict(sweep, only=only), {}))
            tools = required_tools(dict(sweep, only='core-acceptance', development_groups=['core-acceptance']), {})
            self.assertTrue({'cc', 'clang'} <= tools.keys())
        with patch('preflight.shutil.which', return_value='/bin/tool'):
            self.assertIn('zig', required_tools(sweep, {}))
            self.assertIn('zig', required_tools(dict(sweep, only='core', development_groups=['core']), {}))
            for control in ({}, {'only': 'compiler-package'}, {'only': 'core'},
                            {'only': 'value-fuzz', 'compiler': 'external'}, {'only': 'cases', 'compiler': 'external'},
                            {'only': 'release-compile', 'tier': 'full', 'compiler': None}):
                self.assertIn('zig', required_tools(cfg | control, {}))

    def test_workers_look_up_only_the_toolchains_they_use(self):
        missing = {'zig', 'go'}

        def which(name, **_):
            return None if name in missing else '/bin/' + name

        with TemporaryDirectory() as tmp, patch('preflight.shutil.which', which), patch('preflight.subprocess.run'):
            for shard in ('package', 'probes', *CASE_SHARDS):
                gate = Gate(Path(tmp), {'shard': shard, 'tls_suites': True}, 'commit')
                gate.preflight()
                self.assertIn('gcc', gate.tools)
            suites = Gate(Path(tmp), {'shard': 'suites', 'tls_suites': True}, 'commit')
            with self.assertRaisesRegex(ValueError, 'missing required host tools: go$'):
                suites.preflight()
            missing.remove('go')
            with patch('batch.check_tool_capabilities'):
                suites.preflight()
            self.assertIn('go', suites.tools)
            for shard in (None, 'checks', 'fixtures', 'zig-reference'):
                with self.assertRaisesRegex(ValueError, 'missing required host tools: zig$'):
                    required_tools({'shard': shard, 'tls_suites': False}, {})

    def test_preflight_checks_sanitizers(self):
        for flag, label in [('-fsanitize=address,undefined', 'Clang ASan/UBSan'),
                            ('-fsanitize=thread', 'Clang TSan')]:
            def run(argv, **_):
                if flag in argv:
                    raise subprocess.CalledProcessError(1, argv, output='missing library')
                return subprocess.CompletedProcess(argv, 0, stdout='')

            with self.subTest(flag=flag), patch('preflight.subprocess.run', side_effect=run):
                with self.assertRaisesRegex(ValueError, f'preflight: {label} unavailable'):
                    check_tool_capabilities({'tls_suites': False}, {'clang': 'clang'}, {}, Path('/unused'))

    def test_preflight_needs_only_sanitizer_links_without_tls(self):
        with patch('preflight.subprocess.run') as run:
            check_tool_capabilities({'tls_suites': False}, {'clang': 'clang'}, {}, Path('/unused'))
        self.assertEqual([call.args[0][-1] for call in run.call_args_list],
                         ['-fsanitize=address,undefined', '-fsanitize=thread'])

    def test_tls_preflight_uses_local_go_version(self):
        with patch('preflight.subprocess.run') as run:
            for version, acceptable in [('go1.25.9', False), ('go1.26.10-X:nodwarf5', True)]:
                run.return_value.stdout = version
                config = {'tls_suites': True}
                tools = {'clang': 'clang', 'go': 'go'}
                if acceptable:
                    check_tool_capabilities(config, tools, {}, Path('/unused'))
                else:
                    with self.assertRaisesRegex(ValueError, 'local Go 1.26'):
                        check_tool_capabilities(config, tools, {}, Path('/unused'))
                self.assertEqual(run.call_args.args[0], ['go', 'env', 'GOVERSION'])
                self.assertEqual(run.call_args.kwargs['env']['GOTOOLCHAIN'], 'local')
