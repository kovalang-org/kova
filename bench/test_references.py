"""Checks for cached reference lanes: keys, lookup, adoption from a receipt, and cached build columns."""

import unittest

import build_cost as cost
import references as refs

TOOLS = dict(cpu='Architecture: x86_64\nModel name: Example CPU\nCPU(s): 12', ldd='ldd (GNU libc) 2.42',
             clang='clang version 21', zig='0.17.1', go='go version go1.26', rustc='rustc 1.98.0', cargo='cargo 1.98.0')


def sample(lane, cpu, series=0, round_=0):
    return {'lane': lane, 'series': series, 'round': round_, 'cpu_us': cpu, 'max_rss_kib': 10, 'wall_ns': cpu * 1000,
            'cycles:u': cpu, 'instructions:u': cpu, 'branch-misses:u': 0, 'work': 1, 'variable_work': False,
            'stdout': '', 'uptime': 'load'}


class ReferencesTest(unittest.TestCase):
    def test_keys_follow_what_fixes_each_binary(self):
        go = refs.runtime_key('go', TOOLS, 'm1', {'source': {'main.go': 'a'}})
        self.assertEqual(go['cpu'], 'Example CPU')
        self.assertNotEqual(go, refs.runtime_key('go', dict(TOOLS, go='go version go1.27'), 'm1',
                                                 {'source': {'main.go': 'a'}}))
        self.assertNotEqual(go, refs.runtime_key('go', TOOLS, 'm1', {'source': {'main.go': 'b'}}))
        self.assertNotEqual(go, refs.runtime_key('go', TOOLS, 'm2', {'source': {'main.go': 'a'}}))
        # The kernel and the frequency policy are not part of a key.
        self.assertEqual(go, refs.runtime_key('go', dict(TOOLS, kernel='other'), 'm1', {'source': {'main.go': 'a'}}))
        # Rust and hand-written C link glibc dynamically; Go is static.
        newer = dict(TOOLS, ldd='ldd (GNU libc) 2.43')
        self.assertEqual(go, refs.runtime_key('go', newer, 'm1', {'source': {'main.go': 'a'}}))
        rust = {'source': {'main.rs': 'a'}}
        self.assertNotEqual(refs.runtime_key('rust', TOOLS, 'm1', rust), refs.runtime_key('rust', newer, 'm1', rust))
        c = {'source': {'main.c': 'a'}, 'flags': ['-O2']}
        self.assertNotEqual(refs.runtime_key('c-handwritten', TOOLS, 'm1', c),
                            refs.runtime_key('c-handwritten', TOOLS, 'm1', dict(c, flags=['-O3'])))
        spec = dict(hashes={'src/main.rs': 'a'}, edit=['src/main.rs', None, 'x'])
        self.assertNotEqual(refs.build_key('rust', TOOLS, spec),
                            refs.build_key('rust', dict(TOOLS, cargo='cargo 1.99.0'), spec))
        self.assertEqual(refs.runtime_key('clang', TOOLS, 'm1', {}),
                         refs.runtime_key('clang', dict(TOOLS, go='other'), 'm1', {}))

    def test_lookup_names_why_a_lane_runs_live(self):
        key = refs.runtime_key('clang', TOOLS, 'm1', {})
        cache = dict(runtime={'p': {'clang': dict(key=key, rows={'a': {'samples': []}})}}, build={})
        self.assertEqual(refs.lookup_runtime(cache, 'p', 'clang', key, ['a'])[0], {'a': {'samples': []}})
        self.assertEqual(refs.lookup_runtime(cache, 'p', 'go', key, ['a']), (None, 'not cached'))
        self.assertEqual(refs.lookup_runtime(cache, 'p', 'clang', key, ['a', 'b']), (None, 'not cached: b'))
        other = refs.runtime_key('clang', dict(TOOLS, ldd='ldd (GNU libc) 2.43'), 'm1', {})
        self.assertEqual(refs.lookup_runtime(cache, 'p', 'clang', other, ['a']), (None, 'key changed: glibc'))

    def test_receipt_lanes_are_adopted_and_found(self):
        key = refs.runtime_key('go', TOOLS, 'm1', {'source': {'main.go': 'a'}})
        clang_key = refs.runtime_key('clang', TOOLS, 'm1', {})
        spec = dict(hashes={'main.go': 'a'}, edit=['main.go', None, 'x'])
        build_key = refs.build_key('go', TOOLS, spec)
        builds = [dict(samples=[dict(lane=lane, cache=cache, round=0, cpu_us=5, peak_kib=6, max_rss_kib=7, wall_ns=8)
                                for lane in ('native', 'go') for cache in ('cold', 'edit')])]
        data = dict(schema=3, mode='full', date='2026-12-01T01:00:00+08:00', config=dict(reps=2, build_reps=1),
                    prepare=dict(git='abc', rows={'r': {'package': 'p'}},
                                 packages={'p': dict(lanes={'native': {}, 'go': {}}, keys={'go': key, 'clang': clang_key},
                                                     cached={'clang': {}})},
                                 build_rows={'p': dict(lanes={'native': {}, 'go': spec}, keys={'go': build_key})}),
                    results={'r': dict(samples=[sample('go', 9, 0, 0), sample('go', 7, 1, 0), sample('go', 5, 1, 1),
                                                sample('native', 1, 1, 0)],
                                       spread=[{}, {}], errors={}, excluded={})},
                    build_results={'p': {'dev': {'1': builds}, 'release': {'1': builds}}})
        cache = refs.collect(data)
        # Only the last series, only keyed live reference lanes (not native).
        self.assertEqual(list(cache['runtime']['p']), ['go'])
        self.assertEqual([s['cpu_us'] for s in cache['runtime']['p']['go']['rows']['r']['samples']], [7, 5])
        self.assertNotIn('stdout', cache['runtime']['p']['go']['rows']['r']['samples'][0])
        rows, reason = refs.lookup_runtime(cache, 'p', 'go', key, ['r'])
        self.assertIsNone(reason)
        self.assertEqual(rows['r']['date'], data['date'])
        entry, _ = refs.lookup_build(cache, 'p', 'go', build_key)
        self.assertEqual(entry['results']['release']['edit'], [dict(cpu_us=5, peak_kib=6, max_rss_kib=7, wall_ns=8)])

    def test_cached_clang_scores_the_build_budget(self):
        native = [dict(samples=[dict(lane='native', cache=cache, round=0, cpu_us=100, peak_kib=1, max_rss_kib=1,
                                     wall_ns=1) for cache in ('cold', 'edit')])]
        clang = dict(date='2026-12-01T01:02:39+08:00', results={'release': {
            cache: [dict(cpu_us=500, peak_kib=2, max_rss_kib=2, wall_ns=2)] for cache in ('cold', 'edit')}})
        row = dict(lanes={'native': {}}, cached={'clang': clang}, actions=[], errors={}, excluded={})
        data = dict(mode='shared', config=dict(smoke=False, build_reps=1), build_method={},
                    build_results={'map': {'dev': {'1': native}, 'release': {'1': native}}},
                    prepare=dict(tools={}, build_rows={'map': row}))
        tables, notes = cost.report(data, {})
        self.assertIn('| Kova via C (cached 2026-12-01) | release | cold | 1 | 1 | 0.500 [0.500, 0.500] | 0.200× |',
                      '\n'.join(tables['map']))
        self.assertIn('| map | cold | 0.200× | over budget |', '\n'.join(notes))


if __name__ == '__main__':
    unittest.main()
