import copy
from pathlib import Path
import unittest
from unittest.mock import patch

import headline_peers as peers
import headline_summary as h
from results_summary import read_receipt


class Refresh(unittest.TestCase):
    def setUp(self):
        self.base = read_receipt(Path(__file__).parent / 'results/headline.json.gz')
        self.base.pop('peers', None)
        self.live = copy.deepcopy(self.base)
        self.live['config']['lanes'] = list(h.LANES[:2])
        for row in self.live['results'].values():
            row['samples'] = [s for s in row['samples'] if s['lane'] in h.LANES[:2]]
        self.row = next(iter(self.live['results'].values()))

    def test_only_control_and_kova_live(self):
        result = peers.refresh(self.base, self.live)
        self.assertEqual(h.medians(result, 'wall_ns'), h.medians(self.base, 'wall_ns'))
        page = h.render(result)
        self.assertIn('not paired', page)
        self.assertNotIn('same session', page)

    def test_control_drift(self):
        for sample in self.row['samples']:
            if sample['lane'] == peers.CONTROL:
                sample['wall_ns'] *= 1.011
        self.assertIsNone(peers.refresh(self.base, self.live))

    def test_dont_chain_drift(self):
        anchor = peers.control(self.base)
        anchor[next(iter(anchor))] *= .95
        self.base['peers'] = dict(control=anchor)
        self.assertIsNone(peers.refresh(self.base, self.live))

    def test_missing_round(self):
        self.row['samples'].pop()
        self.assertIsNone(peers.refresh(self.base, self.live))

    def test_kernel(self):
        self.live['prepare']['tools']['kernel'] += '-new'
        self.assertIsNone(peers.refresh(self.base, self.live))

    def test_frozen_change(self):
        self.live['prepare']['frozen']['seed'] = 'changed'
        self.assertIsNone(peers.refresh(self.base, self.live))

    def test_source_change(self):
        with patch.object(peers.inputs, 'tools', return_value={}), patch.object(peers.inputs, 'file_hashes') as files:
            files.return_value = {}
            key = peers.fingerprint(self.live['config'])
            files.side_effect = lambda path, *args: {'extra.go': 'new'} if path.name == 'go' else {}
            self.assertNotEqual(key, peers.fingerprint(self.live['config']))

    def test_toolchain(self):
        conf = self.live['config']
        with patch.object(peers.inputs, 'tools', return_value={'cc': 'one'}) as tools:
            key = peers.fingerprint(conf)
            tools.return_value = {'cc': 'two'}
            self.assertNotEqual(key, peers.fingerprint(conf))
