"""The arithmetic, parsing and selection of build_vs_run, without a download or a build of any of its programs."""

import gzip
import json
import os
from pathlib import Path
import signal
import tempfile
import unittest
from unittest.mock import patch

from build_vs_run.builds import CONFIGURE, LANES, PACKAGES, SOURCES, SUITES, TOOLS
from build_vs_run.checks import Case, KNOWN, check_regressions, examples, own_tests, stopped, values, without_dialect
from build_vs_run.measure import LANGUAGE, chart, compile_time, costs, timed_run
from build_vs_run import builds, run
from build_vs_run.run import label, select


def row(build, runs, wrong=(), limited=False):
    return dict(check=dict(wrong=wrong), builds=[dict(cpu_us=x * 1e6, max_rss_kib=1024) for x in build],
                runs={k: [dict(seconds=t, limited=limited) for t in v] for k, v in runs.items()})


class Arithmetic(unittest.TestCase):
    def test_time_ratios_and_selection(self):
        data = {'md4c': row([3, 4, 20], {'a': [1, 2, 9], 'b': [8]}),
                'cmark': row([1], {'a': [25], 'b': [25]}),
                'kmark': row([2], {'a': [1], 'b': [1]})}
        result = chart('kmark', data)
        self.assertEqual(result['baseline'], 'md4c')
        c, kova = result['rows']
        self.assertEqual((c['run_x'], c['build_x']), (1, 1))
        self.assertEqual((kova['run_x'], kova['build_x']), (4, 2))
        self.assertEqual(kova['build_memory_mb'], 1.0)

    def test_wall_selects_the_point_and_preserves_cpu(self):
        data = {'md4c': row([4], {'a': [3]}), 'kmark': row([2], {'a': [1]})}
        for r in data.values():
            r['builds'][0]['wall_ns'] = 2_000_000_000
            r['runs']['a'][0]['wall_seconds'] = 3
        kova = chart('kmark', data)['rows'][1]
        self.assertEqual((kova['build_x'], kova['run_x']), (1, 1))
        self.assertEqual((kova['build_cpu_s'], kova['run_cpu_s']), (2, 1))

    def test_wrong_slow_and_stopped(self):
        data = {'jq': row([1], {'a': [0.1]}, ['a']), 'kjq': row([1], {'a': [2]}),
                'bjq': row([1], {'a': [120]}, ['a'], True), 'jaq': row([1], {'a': [5]}, ['a'])}
        self.assertEqual(costs(data, 'a'), {'jq': 2, 'kjq': 2, 'bjq': 120, 'jaq': 5})
        self.assertTrue(chart('kjq', data)['rows'][2]['run_limited'])
        del data['kjq']
        with self.assertRaises(ValueError):
            costs(data, 'a')


class Parsing(unittest.TestCase):
    def test_cpu_limit(self):
        self.assertTrue(stopped(-signal.SIGXCPU))
        self.assertTrue(stopped(-signal.SIGKILL))
        self.assertFalse(stopped(-signal.SIGSEGV))

    def test_spec(self):
        fence = '`' * 32
        self.assertEqual(examples(f'{fence} example\na→b\n.\n<p>ab</p>\n{fence}\n'),
                         [('a\tb\n', '<p>ab</p>\n')])

    def test_dialect_does_not_hide_bad_links(self):
        raw = b'<a href="http://x">x</a> <x-equation>y</x-equation> <a href="z">x</a>'
        text, counts = without_dialect(raw, b'x $y$ x')
        self.assertEqual(text, b'x $y$ <a href="z">x</a>')
        self.assertEqual(counts, {'bare_links': 1, 'equations': 1})

    def test_jq(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / 'a.test').write_text('# comment\n.[]\n[1,2]\n1\n2\n\n%%FAIL\nbad\nerror\n')
            self.assertEqual(list(own_tests(folder)), [('.[]', '[1,2]', ['1', '2']), ('bad', 'null', None)])
        self.assertEqual(values(['{"b":0,"a":1}']), values(['{"a":1.0,"b":-0}']))


class Launch(unittest.TestCase):
    def build(self, script):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / 'project'
            project.mkdir()
            return compile_time(['sh', '-c', script], project, dict(PATH=os.defpath), project / 'exe')

    def test_a_build_reports_cpu_and_memory(self):
        reading = self.build('echo noise; echo noise >&2; echo > exe; chmod +x exe')
        self.assertEqual(reading['cpu_us'], reading['user_us'] + reading['sys_us'])
        self.assertGreater(reading['max_rss_kib'], 0)
        self.assertGreater(reading['wall_ns'], 0)

    def test_run_sums_elapsed_time_across_processes(self):
        run = timed_run('kjq', ['/bin/true'], Case(count=2), False)
        self.assertGreater(run['wall_seconds'], 0)
        self.assertEqual(run['wall_seconds'], sum(s['wall_ns'] for s in run['samples']) / 1e9)

    def test_a_failed_build_stops_the_run_with_its_output(self):
        with self.assertRaisesRegex(ValueError, '(?s)exited 3.*the reason'):
            self.build('echo the reason; exit 3')


class Cache(unittest.TestCase):
    def test_another_run_publishes_while_unpacking(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / 'tool'

            def extract(args):
                (Path(args[4]) / 'tool').write_text('second')
                dest.mkdir()
                (dest / 'tool').write_text('first')

            with patch.object(builds.pinned, 'fetch'), patch.object(builds, 'run', extract):
                builds.unpack('url', 'sha', dest)
            self.assertEqual((dest / 'tool').read_text(), 'first')


class Scope(unittest.TestCase):
    def test_every_lane_has_its_parts(self):
        self.assertEqual(set(LANES), {name for names in SUITES.values() for name in names})
        self.assertLessEqual({tool for tool, *_ in LANES.values()}, {'cc', 'kova', *TOOLS})
        self.assertLessEqual({tool for tool, *_ in LANES.values()}, set(LANGUAGE))
        self.assertLessEqual({n.split('+')[0] for n in LANES if n not in PACKAGES}, set(SOURCES))
        self.assertLessEqual({*CONFIGURE, *KNOWN}, set(LANES))

    def test_only_new_failures_fail_a_check(self):
        check_regressions({'jq': {'wrong': {'defs': 'exit 3'}}})
        with self.assertRaises(ValueError):
            check_regressions({'jq': {'wrong': {'empty': 'other output'}}})

    def test_selection_keeps_what_the_figures_need(self):
        self.assertEqual(select(['goldmark'], True), {'kmark': ['cmark', 'goldmark']})
        self.assertEqual(select(['foot'], True), {'kvt': SUITES['kvt']})
        self.assertEqual(select(['gojq'], False), {'kjq': SUITES['kjq']})
        self.assertEqual(select(['kmark', 'kvt'], True), {'kmark': ['cmark', 'kmark'], 'kvt': SUITES['kvt']})

    def test_results_name_their_date_and_toolchains(self):
        text = label(dict(started='2026-12-24T01:02:03+00:00', rough=True,
                          versions={'cc': ['cc (GCC) 15.3.1', 'GNU ld'], 'go': ['go version go1.27.5'],
                                    'kova': ['kova 0.2.0']}))
        self.assertTrue(text.startswith(
            f"2026-12-24, rough, one repeat. cc (GCC) 15.3.1, Go {TOOLS['go'][0]}, kova 0.2.0. Cold release build"), text)


class Peers(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.machine = dict(started='2026-12-27', cpu='cpu', affinity=[0], repeats=1, rough=True,
                            kernel='kernel', tools=TOOLS, warm=run.WARM, peer_files={},
                            sources=SOURCES, commands=run.commands(LANES), kova_sha256='old',
                            versions={'cc': ['cc'], 'kova': ['kova 0.2.0']}, release='v0.3.0')
        run.save(self.folder / 'machine.json', self.machine)
        for suite, names in SUITES.items():
            programs = {n: row([1], {'a': [2]}) for n in names}
            with gzip.open(self.folder / f'{suite}.json.gz', 'wt') as f:
                json.dump(dict(cases={'a': Case()._asdict()}, programs=programs, host=['old'], rough=True), f)
        self.current = dict(self.machine, started='2026-12-28', versions={'cc': ['cc'], 'kova': ['kova 0.3.2']}, kova_sha256='new')
        del self.current['release']

    def test_replace_only_selected_rows(self):
        out = self.folder / 'out'
        out.mkdir()
        checked = {'kmark': ({'kmark': ['exe']}, {'a': Case()}, {})}
        fresh = row([0.5], {'a': [0.1]}, ['a'])
        with (patch.object(run, 'receipt', return_value=self.current), patch.object(run, 'digest', return_value='hash'),
              patch.object(run, 'measure', return_value=[({'kmark': fresh}, ['new'])])):
            run.publish(out, self.folder, checked, 1, self.folder)
        release = run.load(out, 'release')
        self.assertEqual(set(release), {'_', *SUITES})
        self.assertIn('kmark: kova 0.3.2 on 2026-12-28', release['_'])
        self.assertIn('kjq: Kova 0.3.0 on 2026-12-27', release['_'])
        point = next(r for r in release['kmark']['rows'] if r['program'] == 'kmark')
        self.assertEqual((point['build_x'], point['run_x']), (2, 1))  # wrong answer still penalised
        self.assertEqual(run.load(out, 'kjq'), run.load(self.folder, 'kjq'))
        result = run.load(out, 'kmark')
        self.assertEqual((result['peer_host'], result['host']), (['old'], ['new']))
        self.assertEqual(result['programs']['cmark'], run.load(self.folder, 'kmark')['programs']['cmark'])
        later = dict(self.current, started='2026-12-29')
        reused = run.reuse(out, later, {'kvt': result['cases']})
        self.assertEqual(later['peers'], self.machine)
        self.assertEqual(later['kova_runs']['kmark']['started'], '2026-12-28')
        self.assertEqual(reused['kmark'], result)

    def test_only_kova_sources_can_change(self):
        self.current['sources'] = dict(SOURCES, kjq=['new'])
        cases = run.load(self.folder, 'kjq')['cases']
        run.reuse(self.folder, self.current, {'kjq': cases})
        self.assertEqual(self.current['sources']['kjq'], ['new'])
        self.current['peer_files'] = {'drivers/foot/main.c': 'changed'}
        with self.assertRaisesRegex(ValueError, 'drivers'):
            run.reuse(self.folder, self.current, {})
        self.current['peer_files'] = {}
        self.current['sources']['jq'] = ['new']
        with self.assertRaisesRegex(ValueError, 'sources'):
            run.reuse(self.folder, self.current, {})

    def test_refresh_one_language(self):
        fresh = {'bmd', 'bjq', 'blood-vt'}
        self.current.update(tools=dict(TOOLS, blood=['new']), sources=dict(SOURCES, blood=['new']))
        self.current['versions']['blood'] = ['blood new']
        with self.assertRaisesRegex(ValueError, 'tools'):
            run.reuse(self.folder, dict(self.current), {}, fresh - {'bmd'})  # a kept peer has the old compiler
        run.reuse(self.folder, self.current, {}, fresh)
        peers = self.current['peers']
        self.assertEqual([peers['started'], *(peers[k]['blood'] for k in ('tools', 'sources', 'versions'))],
                         ['2026-12-27', ['new'], ['new'], ['blood new']])
        self.assertEqual(peers['refreshed'], dict.fromkeys(sorted(fresh), '2026-12-28'))
        self.assertTrue(label(self.current).startswith(
            'Peers 2026-12-27, bjq 2026-12-28, blood-vt 2026-12-28, bmd 2026-12-28, rough'), label(self.current))
        for change in (dict(sources=dict(SOURCES, vtebench=['new'])), dict(tools=dict(TOOLS, go=['new']))):
            with self.assertRaises(ValueError):  # an input, another language's compiler
                run.reuse(self.folder, dict(self.current, **change), {}, fresh)

    def test_a_kept_peer_must_answer_as_before(self):
        checks = {'kvt': dict(wrong={}), 'foot': dict(wrong={'a': 'screen'})}
        checked = {'kvt': ({'kvt': ['exe']}, {'a': Case()}, checks)}
        with (patch.object(run, 'receipt', return_value=self.current),
              self.assertRaisesRegex(ValueError, 'answers from foot')):
            run.publish(self.folder / 'out', self.folder, checked, 1, self.folder)

    def test_refuse_unlike_runs(self):
        for field, value in [('cpu', 'other'), ('affinity', [1]), ('repeats', 3), ('sources', {}), ('commands', {}),
                             ('kernel', 'other'), ('tools', {})]:
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                run.save(self.folder / 'machine.json', dict(self.machine, **{field: value}))
                run.reuse(self.folder, self.current, {})
        run.save(self.folder / 'machine.json', self.machine)
        with self.assertRaisesRegex(ValueError, 'cases'):
            run.reuse(self.folder, self.current, {'kvt': {}})


class ScreenVotes(unittest.TestCase):
    def test_replay_checks_every_point_again_without_kova_voting(self):
        from build_vs_run import checks
        with tempfile.TemporaryDirectory() as folder, patch.object(checks, 'recordings', return_value={'one': Case()}):
            work = Path(folder)
            # Two peers agree, two disagree and the rest time out. A tie accepts both screens.
            names = SUITES['kvt']
            answers = dict.fromkeys(names, 'stopped')
            for i, name in enumerate(names[:4]):
                answers[name] = ('a' if i < 2 else 'b') * 64
            answers['kvt'] = 'a' * 64
            with patch.object(checks, 'screen', side_effect=lambda cmd, _: answers[cmd]):
                _, full = checks.terminal_checks(work, {n: n for n in names})
            self.assertFalse(full['kvt']['wrong'])
            run.save(work / 'kvt.json', dict(cases={'one': {}}, programs={'kvt': dict(check=dict(
                screen_key='before', **full['kvt']))}))
            self.assertIsNone(run.saved_screens(work, 'changed'))
            screens = run.saved_screens(work, 'before')
            self.assertEqual(len(screens), 9)
            self.assertNotIn('kvt', screens['one'])
            with patch.object(checks, 'screen', side_effect=['b' * 64] * 8 + ['c' * 64]) as live:
                _, refreshed = checks.terminal_checks(work, {'kvt': 'new'}, screens)
            self.assertEqual(live.call_count, 9)
            self.assertIn('one', refreshed['kvt']['wrong'])
