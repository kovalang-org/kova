"""Checks for the self-checking program generator; run with python3 -B tools/soundness/test_value_fuzz.py."""

import hashlib
import inspect
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import value_fuzz as vf  # noqa: E402

# The seeds the gate's short run covers (tools/gate/batch.py, VALUE_FUZZ_SEEDS).
GATE = range(1000)


def stand_in(directory, given_up):
    """A `kova` that gives up on the check of the programs whose text has `given_up`, and passes everything else."""
    kova = Path(directory) / 'kova'
    kova.write_text(f'''#!{sys.executable}
import pathlib, sys
if sys.argv[1] == 'check' and any({given_up!r} in f.read_text() for f in pathlib.Path('.').rglob('*.kova')):
    print("a.kova:1:1: error[cannot-check]: the compiler can't check this construct yet: it may be right")
    sys.exit(1)
''')
    kova.chmod(0o755)
    return kova


class ValueFuzzTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tags = {seed: vf.program(seed).tags() for seed in GATE}

    def test_a_seed_replays_whatever_the_hash_seed(self):
        def generate(hash_seed):
            return subprocess.check_output(
                [sys.executable, '-B', '-c', 'import value_fuzz as v; print([v.source(i) for i in range(64)])'],
                cwd=Path(__file__).resolve().parent, env=dict(os.environ, PYTHONHASHSEED=hash_seed))

        self.assertEqual(generate('1'), generate('2'))

    def test_the_stamp_covers_the_random_source(self):
        want = Path(vf.__file__).read_bytes() + inspect.getsource(vf.Random).encode()
        self.assertEqual(hashlib.sha256(want).hexdigest()[:12], vf.STAMP)

    def test_seeds_differ(self):
        self.assertEqual(64, len({vf.source(i) for i in range(64)}))

    def test_the_model_reads_std_as_documented(self):
        self.assertEqual(vf.lines_of("a\n\nb\n"), ["a", "", "b"])
        self.assertEqual(vf.lines_of("a\nb"), ["a", "b"])
        self.assertEqual(vf.lines_of(""), [])
        self.assertEqual(vf.lines_of("\n"), [""])

    def test_every_axis_is_reached_in_the_gate_seeds(self):
        units = [t for ts in self.tags.values() for t in ts]
        seen = lambda key: {x for t in units for x in (t[key] if isinstance(t[key], list) else [t[key]])}  # noqa: E731
        self.assertLessEqual(set(vf.SOURCES) | {"bag", "bag_list"}, seen("inner"))
        self.assertLessEqual(set(vf.CONTEXTS), seen("context"))
        self.assertLessEqual({"range", "list", "lines", "entries", "useriter", "arrays", "set"}, seen("outer"))
        self.assertLessEqual(set(vf.ACTS) | {"optmut_pre", "return_view"}, seen("acts"))
        self.assertLessEqual({"loop", "find"} | {"value:" + w for w in vf.VALUE_DECLS}, seen("unit"))
        self.assertLessEqual({"vector:" + lane for lane in vf.VECTORS}, seen("unit"))
        self.assertLessEqual({*vf.WRAPPING, *vf.COMPARES}, seen("acts"))
        self.assertTrue(any(t.get("equal") for t in units))
        self.assertEqual({"fn", "test"}, seen("placement"))
        self.assertEqual({True, False}, seen("main"))
        self.assertEqual({True, False}, seen("reads_outer"))

    def test_known_native_gaps_are_asked_in_the_gate_seeds(self):
        # Shapes valid programs declined natively before; each must stay in the short run.
        shapes = {
            "a writable optional get before a user iterator loop":
                lambda t: "optmut_pre" in t["acts"] and "useriter" in (t["inner"], t["outer"]),
            "an optional struct stored inside a lines or split loop":
                lambda t: {"best_lit", "best_own"} & set(t["acts"]) and t["inner"] in ("lines", "split"),
            "a map loop inside a range loop reading its index":
                lambda t: t["outer"] == "range" and t["inner"] in ("entries", "values") and t["reads_outer"],
            "a map view call under a lock":
                lambda t: t["context"] in ("lock", "lockmut", "rwlock", "rwlockmut")
                and {"get_scalar", "at_push", "merge"} & set(t["acts"]) and t["state"],
            "a spawn in a String iterator loop": lambda t: t["context"] == "spawn" and t["inner"] in ("lines", "split"),
            "a view returned from a user iterator loop": lambda t: t["unit"] == "find" and t["inner"] == "bag",
        }
        for name, asks in shapes.items():
            with self.subTest(name):
                self.assertTrue(any(asks(t) for ts in self.tags.values() for t in ts))

    def test_programs_render_and_smaller_steps_keep_their_model(self):
        for seed in range(300):
            prog = vf.program(seed)
            files = vf.render(prog)
            self.assertEqual(set(files), {"main.kova", "p.test.kova"})
            self.assertIn("testing::expect(", files["p.test.kova"])
            for text in files.values():
                self.assertEqual(bool(re.search(r"\bstd::(?!testing)", text)), text.startswith("import std\n"), seed)
            for smaller in vf.smaller(prog):
                vf.render(smaller)

    def test_signatures(self):
        self.assertEqual(vf.signature(125, 'm.kova:1:2: native test blocked in f: a reason\tp.test.kova "t"\n', "test"),
                         "decline: a reason")
        self.assertEqual(vf.signature(1, 'FAIL  p.test.kova "u"\n      panic: expect failed: d == "2"\n'
                                         '        d: "1" at p.test.kova:3:5\n', "test"), "wrong-value")
        self.assertEqual(vf.signature(1, "", "run"), "wrong-value")
        self.assertEqual(vf.signature(0, "1 test: 1 passed, 0 failed\n", "test"), "pass")
        two = ('m.kova:1:2: native test blocked in f: first\tp.test.kova "t"\n'
               'm.kova:3:2: native test blocked in g: second\tp.test.kova "u"\n')
        # a sanitizer's report is a finding, whatever else declined
        self.assertNotIn("decline", vf.signature(125, two + "==1==ERROR: AddressSanitizer: heap-use-after-free\n", "test"))
        self.assertEqual(vf.declines_in(two), ["first", "second"])

    def test_a_known_decline_hides_no_other(self):
        known = {"first": "repro"}
        two = ('m.kova:1:2: native test blocked in f: std iterator: first\tp.test.kova "t"\n'
               'm.kova:3:2: native test blocked in g: second\tp.test.kova "u"\n')
        sig = vf.signature(125, two, "test")
        self.assertEqual(sig, "decline: std iterator: first")
        self.assertEqual((vf.sort_run(sig, two, known).cls, vf.sort_run(sig, two, known).sig),
                         ("FINDING", "decline: second"))
        self.assertEqual(vf.sort_run(sig, two, known | {"second": "repro"}).cls, "declined")
        # the decline set: a program's recorded reason alone
        self.assertEqual(vf.recorded(sig, two, "std iterator: first")[0], "CHANGED")
        one = two.splitlines()[0] + "\n"
        self.assertEqual(vf.recorded(vf.signature(125, one, "test"), one, "std iterator: first")[0], "known")

    def test_a_map_of_lists_shows_every_value(self):
        self.assertEqual(vf.digest_model("lists", {"k": [3, 4], "j": []}), "lists=k:3.4.,j:,;")
        self.assertIn('        d->append("${z}.")', vf.digest_lines("lists", "lists"))

    def test_a_ring_starts_at_its_head_modulo_its_slots(self):
        d = vf.Data(text="", csv="", xs=[], ring=["a", "b"], head=3, m={}, set=[], n=0)
        self.assertEqual([it.s for it in vf.items("useriter", d)], ["b", "a"])

    def test_each_recorded_decline_is_one_reason_and_a_test(self):
        # The set may be empty, its directory gone.
        for d in sorted(vf.DECLINES.iterdir() if vf.DECLINES.is_dir() else ()):
            with self.subTest(d.name):
                self.assertEqual(len((d / "decline.txt").read_text().splitlines()), 1)
                self.assertTrue(list(d.rglob("*.test.kova")))

    def test_a_checker_that_gives_up_on_everything_fails_the_run_and_one_program_among_many_does_not(self):
        def run(given_up, seeds='0..149'):
            with tempfile.TemporaryDirectory() as tmp:
                done = subprocess.run([sys.executable, '-B', vf.__file__, 'run', '--seeds', seeds, '--kova', stand_in(tmp, given_up),
                                       '--out', Path(tmp) / 'out'], capture_output=True, text=True)
            return done.returncode, done.stdout
        status, said = run('')
        self.assertEqual(status, 1, said)
        self.assertRegex(said, 'FAILED: none of [1-9][0-9]* valid programs was accepted')
        status, said = run(max(vf.render(vf.program(7)).values(), key=len))
        self.assertEqual(status, 0, said)
        self.assertRegex(said, 'given up as cannot-check: 1 of [1-9][0-9]+ valid programs')
        self.assertNotIn('FAILED', said)

    def test_the_limit(self):
        limit = vf.UNDECIDED_LIMIT
        self.assertLessEqual(limit, 0.05)
        self.assertFalse(vf.too_many_undecided(int(limit * 1000), 1000, 900, limit))
        self.assertIn('the limit is', vf.too_many_undecided(int(limit * 1000) + 1, 1000, 900, limit))
        self.assertTrue(vf.too_many_undecided(0, 1000, 0, limit))


if __name__ == '__main__':
    unittest.main()
