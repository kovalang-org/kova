"""Checks for the random-program fuzzer; run with python3 -B tools/soundness/test_fuzz.py."""

import hashlib
import inspect
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import fuzz  # noqa: E402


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


class FuzzTest(unittest.TestCase):
    def test_a_seed_replays_whatever_the_hash_seed(self):
        def generate(hash_seed):
            return subprocess.check_output(
                [sys.executable, '-B', '-c', 'import fuzz; print([fuzz.source(i) for i in range(64)])'],
                cwd=Path(__file__).resolve().parent, env=dict(os.environ, PYTHONHASHSEED=hash_seed))

        self.assertEqual(generate('1'), generate('2'))

    def test_the_stamp_covers_the_random_source(self):
        # difftest's SplitMix64 maps seeds to programs as much as this file does
        want = Path(fuzz.__file__).read_bytes() + inspect.getsource(fuzz.Random).encode()
        self.assertEqual(hashlib.sha256(want).hexdigest()[:12], fuzz.STAMP)

    def test_seeds_differ(self):
        self.assertEqual(64, len({fuzz.source(i) for i in range(64)}))

    def test_programs_declare_what_they_call_and_no_more(self):
        for seed in range(200):
            text = fuzz.source(seed)
            body = text[text.index('test "p"'):]
            for name in fuzz.closure(body):
                self.assertTrue(re.search(rf"(fn|->|iterator) ?{name}[<(]", text) or name in fuzz.TYPES,
                                (seed, name))
            for name in fuzz.HELPERS:
                if re.search(rf"\bfn {name}[<(]", text):
                    self.assertIn(name, fuzz.closure(body), (seed, name))
            self.assertEqual("taskgroup" in body, "(io: std::Io)" in body, seed)

    def test_the_surface_is_reached(self):
        text = "".join(fuzz.source(i) for i in range(600))
        for form in ("ListCase.Both =>", "match ", " in mut ", ".get(0)", "Tracked{", "Duo{ a: ", "->reset_with(", "mem::replace(",
                     "mem::swap(", "taskgroup (io)", "spawn ", "twice(", "items(0, ", "apply_mut(", "own ",
                     "let w", ".trim()", "[1..]", "first(0, ", "name_of(0, ", "slot(0, mut ", "!= null",
                     "break", "continue", "->push(own "):
            self.assertIn(form, text)

    def test_a_variant_field_beside_a_change_of_its_subject_is_asked_often(self):
        # A narrowed variant field given in one statement beside `mut`, `own` or
        # `->` of what it lies in; ~1 in 2,000 programs before `Gen.block`'s lead, too rare for a
        # 20-minute run
        def asks(text):
            lines = text.split("\n")
            for i, l in enumerate(lines[:-1]):
                m = re.match(r"\s*match (\w+) \{$", l)
                b = re.match(r"\s*([EF])\.[AG] =>", lines[i + 1])
                if m and b and any(re.search(rf"\b{m.group(1)}\.[sn]\b", x) and
                                   re.search(rf"(mut|own) {m.group(1)}\b|\b{m.group(1)}->", x) for x in lines[i + 2:]):
                    return True
            return False

        self.assertGreater(sum(asks(fuzz.source(i)) for i in range(400)), 12)

    def test_a_change_in_place_still_frees_what_a_held_view_reads(self):
        # a view given by address reads a new value in the same place after the change; the bytes
        # a view into it holds are freed (p09d)
        mix = fuzz.HELPERS["mix_e_s"]
        self.assertLess(mix.index("let h = b.trim()"), mix.index("chg_e(0, mut a)"))
        self.assertIn("rd_s(0, h)", mix)
        both = fuzz.HELPERS["both_n_f"]
        self.assertLess(both.index("let h = a.name.trim()"), both.index("chg_f(0, mut b)"))
        self.assertIn("rd_s(0, h)", fuzz.HELPERS["give_e_s"])
        self.assertIn("x.* = E.B", fuzz.HELPERS["chg_e"])

    def test_an_unread_local_is_left_out_and_an_unchanged_var_is_a_let(self):
        prog = fuzz.Prog([fuzz.Stmt(["var x1 = mk_s(1)"], decl="x1"),
                          fuzz.Stmt(["var x2 = mk_s(2)"], decl="x2"),
                          fuzz.Stmt(["var x3 = mk_l(3)"], decl="x3"),
                          fuzz.Stmt(["sink += rd_s(sink, x2)"]),
                          fuzz.Stmt(["x3->push(mk_s(4))"]),
                          fuzz.Stmt(["for y4 in x3 {"], [([fuzz.Stmt(["sink += 1"])], 1, ["}"])], item="y4")])
        text = fuzz.render(prog)
        self.assertNotIn("x1", text)
        self.assertIn("    let x2 = mk_s(2)", text)
        self.assertIn("    var x3 = mk_l(3)", text)
        self.assertIn("    for _ in x3 {", text)
        self.assertNotIn("fn chg_s(", text)

    def test_a_variant_payload_write_keeps_its_var(self):
        prog = fuzz.Prog([fuzz.Stmt(["var x1 = mk_e(1)"], decl="x1"),
                          fuzz.Stmt(["match x1 {", "    E.A => {"],
                                    [([fuzz.Stmt(["x1.s = mk_s(2)"])], 2, ["    }", "    E.B => {"]),
                                     ([], 2, ["    }", "}"])])])
        self.assertIn("    var x1 = mk_e(1)", fuzz.render(prog))

    def test_an_empty_arm_is_braces(self):
        prog = fuzz.Prog([fuzz.Stmt(["var x1 = mk_e(1)"], decl="x1"),
                          fuzz.Stmt(["match x1 {", "    E.A => {"],
                                    [([], 2, ["    }", "    E.B => {"]),
                                     ([fuzz.Stmt(["sink += 1"])], 2, ["    }", "}"])])])
        text = fuzz.render(prog)
        self.assertIn("        E.A => {}\n        E.B => {\n            sink += 1\n        }\n    }\n", text)
        for seed in range(300):
            self.assertNotRegex(fuzz.source(seed), r"(?m)^\s*pass$|=> \{\n\s*\}", seed)

    def test_minimise_keeps_what_the_finding_needs(self):
        prog = fuzz.program(7)
        stmts = list(fuzz.walk(prog.body))
        self.assertGreater(len(stmts), 3)
        keep = [s for s in stmts if not s.blocks and not s.decl and s.head][-1].head[0].strip()

        def still(p):
            return keep in fuzz.render(p)

        small = fuzz.minimise(prog, still)
        self.assertIn(keep, fuzz.render(small))
        self.assertLessEqual(len(list(fuzz.walk(small.body))), 3)

    def test_classify(self):
        asan = "      ==1==ERROR: AddressSanitizer: heap-use-after-free on address 0x7b\n"
        self.assertEqual(("AddressSanitizer:heap-use-after-free", True), fuzz.classify(1, asan))
        self.assertEqual(("tsan:data-race", True),
                         fuzz.classify(1, "WARNING: ThreadSanitizer: data race (pid=1)\n"))
        self.assertEqual(("ubsan:load-of-misaligned-address", True),
                         fuzz.classify(1, "x.c:1:2: runtime error: load of misaligned address 0x1\n"))
        self.assertEqual(("pass", False), fuzz.classify(0, "1 test: 1 passed\n"))
        self.assertEqual(("panic", False),
                         fuzz.classify(1, "FAIL  p.test.kova \"p\"\n      panic: index 1 is out of range\n"))
        self.assertEqual(("timeout", True), fuzz.classify(None, ""))
        self.assertEqual(("exit3", True), fuzz.classify(3, "something else\n"))
        blocked = 'p.test.kova:3:4: native test blocked in f: a reason\tp.test.kova "p"\n'
        self.assertEqual(("unsupported", False), fuzz.classify(125, blocked))
        self.assertEqual(("exit125", True), fuzz.classify(125, "no reason given\n"))
        # the checking heap's reports are findings, beside a `try` error or as a panic
        error = "      an error left the test through the `try` at p.test.kova:9:5: Failure.Bad\n"
        leak = "      heap check: leak: 1 block (32 bytes) allocated at p.test.kova:8:5, never freed\n"
        self.assertEqual(("error", False), fuzz.classify(1, error))
        self.assertEqual(("heap:leak", True), fuzz.classify(1, error + leak))
        self.assertEqual(("heap:leak", True), fuzz.classify(0, leak))
        for text, kind in (("heap check: write to freed memory (a block of 8 bytes allocated at p.test.kova:3:4)",
                            "write-to-freed-memory"),
                           ("double free (a block of 8 bytes allocated at p.test.kova:3:4)", "double-free"),
                           ("read or write of freed memory (a block of 1 byte allocated at p.test.kova:3:4)",
                            "read-or-write-of-freed-memory"),
                           ("free of 0x7f00, which is no block the heap gave out", "not-a-block")):
            self.assertEqual(("heap:" + kind, True),
                             fuzz.classify(1, f'FAIL  p.test.kova "p"\n      panic: {text} at p.test.kova:9:9\n'))

    def test_declines_are_listed_by_reason_and_exit_2(self):
        with tempfile.TemporaryDirectory(prefix="kova-fuzz-test.", dir="/var/tmp") as tmp:
            tmp = Path(tmp)
            # A stand-in kova: accepts everything; with DECLINE set, declines by whether the program spawns.
            kova = tmp / "kova"
            kova.write_text("#!/bin/sh\n[ \"$1\" = check ] && exit 0\n"
                            "[ -z \"$DECLINE\" ] && echo '1 test: 1 passed' && exit 0\n"
                            "if grep -q taskgroup p.test.kova; then r='spawn reason'; else r='iterator reason'; fi\n"
                            "printf 'native test blocked: %s\\tp.test.kova \"p\"\\n' \"$r\"\nexit 125\n")
            kova.chmod(0o755)

            def run(out, **env):
                return subprocess.run([sys.executable, "-B", Path(fuzz.__file__), "run", "--seeds", "0..9", "-j", "1",
                                       "--kova", kova, "--out", tmp / out], capture_output=True, text=True,
                                      env=dict(os.environ, **env))

            clean = run("clean")
            self.assertEqual(0, clean.returncode, clean.stdout + clean.stderr)
            self.assertNotIn("declin", clean.stdout)
            r = run("declines", DECLINE="1")
            self.assertEqual(2, r.returncode, r.stdout + r.stderr)
            spawns = [s for s in range(10) if "taskgroup" in fuzz.source(s)]
            plain = [s for s in range(10) if s not in spawns]
            self.assertTrue(spawns and plain)
            top = sorted([(-len(spawns), spawns[0], "spawn reason"), (-len(plain), plain[0], "iterator reason")])
            self.assertEqual(
                ["fuzz: native declines (not findings): 10 programs, 2 reasons",
                 *(f"fuzz: declined {-n} (seed {s}): {why}" for n, s, why in top)],
                [line for line in r.stdout.splitlines() if "declin" in line])
            self.assertIn("accepted (unsupported 10), 0 findings", r.stdout)
            rows = (tmp / "declines" / "results.tsv").read_text().splitlines()
            self.assertEqual("class\tblocker", rows[0][-len("class\tblocker"):])
            row = rows[1 + spawns[0]].split("\t")
            self.assertEqual([str(spawns[0]), "unsupported", "UNSUPPORTED", "spawn reason"], [row[0], *row[-3:]])


    def test_a_rejection_outside_the_ownership_rules_fails_and_names_its_code(self):
        with tempfile.TemporaryDirectory(prefix="kova-fuzz-test.", dir="/var/tmp") as tmp:
            tmp = Path(tmp)
            # A stand-in kova: rejects every program with the codes in REJECT, else passes it.
            kova = tmp / "kova"
            kova.write_text("#!/bin/sh\nif [ \"$1\" = check ]; then\n  [ -z \"$REJECT\" ] && exit 0\n"
                            "  for c in $REJECT; do echo \"p.test.kova:1:1: error[$c]: no\"; done\n  exit ${CHECKRC:-1}\nfi\n"
                            "[ -n \"$TESTOUT\" ] && printf \"$TESTOUT\" && exit 1\necho '1 test: 1 passed'\n")
            kova.chmod(0o755)

            def run(*argv, **env):
                return subprocess.run([sys.executable, "-B", Path(fuzz.__file__), *argv, "--kova", kova],
                                      capture_output=True, text=True, env=dict(os.environ, **env))

            ok = run("run", "--seeds", "0..4", "-j", "1", "--out", tmp / "ok", REJECT="moved view-store")
            self.assertEqual(0, ok.returncode, ok.stdout + ok.stderr)
            self.assertNotIn("no verdict", ok.stdout)
            bad = run("run", "--seeds", "0..4", "-j", "1", "--out", tmp / "bad", REJECT="moved arm-pass")
            self.assertEqual(3, bad.returncode, bad.stdout + bad.stderr)
            self.assertIn("5 programs rejected for no ownership rule: arm-pass 5 (seed 0)", bad.stdout)
            rows = (tmp / "bad" / "results.tsv").read_text().splitlines()[1:]
            self.assertEqual({"SLIP"}, {r.split("\t")[5] for r in rows})
            replay = run("replay", "674", REJECT="arm-pass")
            self.assertEqual(3, replay.returncode, replay.stdout + replay.stderr)
            self.assertIn("seed 674: no verdict: rejected with arm-pass", replay.stdout)
            self.assertEqual(0, run("replay", "674", REJECT="same-value").returncode)
            # a check that crashed after printing an ownership code is no verdict either
            crash = run("replay", "674", REJECT="same-value", CHECKRC="134")
            self.assertEqual(3, crash.returncode, crash.stdout + crash.stderr)
            self.assertIn("seed 674: no verdict: rejected with exit134", crash.stdout)
            # a heap report beside a `try` error, or as a panic, is a finding
            for out in ("      an error left the test through the `try` at p.test.kova:9:5: Failure.Bad\\n"
                        "      heap check: leak: 1 block (32 bytes) allocated at p.test.kova:8:5, never freed\\n",
                        "      panic: double free (a block of 8 bytes allocated at p.test.kova:3:4) at p.test.kova:9:9\\n"):
                heap = run("replay", "674", TESTOUT=out)
                self.assertEqual(1, heap.returncode, heap.stdout + heap.stderr)
                self.assertIn("FINDING", heap.stdout)
            self.assertEqual(0, run("replay", "674", TESTOUT="      panic: index 1 is out of range\\n").returncode)

    def test_a_checker_that_gives_up_on_everything_fails_the_run_and_one_program_among_many_does_not(self):
        def run(given_up, seeds='0..59'):
            with tempfile.TemporaryDirectory() as tmp:
                done = subprocess.run([sys.executable, '-B', fuzz.__file__, 'run', '--seeds', seeds, '--kova', stand_in(tmp, given_up),
                                       '--out', Path(tmp) / 'out'], capture_output=True, text=True)
            return done.returncode, done.stdout
        status, said = run('')
        self.assertEqual(status, 1, said)
        self.assertRegex(said, 'FAILED: none of [1-9][0-9]* valid programs was accepted')
        one = next(i for i in range(200) if not fuzz.program(i).violations)
        status, said = run(fuzz.source(one), '0..199')
        self.assertEqual(status, 0, said)
        self.assertRegex(said, 'given up as cannot-check: 1 of [1-9][0-9]+ valid programs')
        self.assertNotIn('FAILED', said)

    def test_what_an_ownership_error_brings_is_no_slip_in_a_program_that_breaks_a_rule(self):
        def slips(codes, violating=True):
            return fuzz.slips(fuzz.Outcome('reject', codes, '-', False), violating)
        self.assertEqual(slips('borrowed-by-task,unassigned'), [])
        self.assertEqual(slips('enum-field'), [])
        self.assertEqual(slips('unassigned'), ['unassigned'])
        self.assertEqual(slips('unknown-name,borrowed'), ['unknown-name'])
        self.assertEqual(slips('borrowed,unassigned', False), ['unassigned'])
        self.assertEqual(slips('enum-field', False), ['enum-field'])
        self.assertEqual(slips('cannot-check', False), [])

    def test_the_limit(self):
        limit = fuzz.UNDECIDED_LIMIT
        self.assertLessEqual(limit, 0.05)
        self.assertFalse(fuzz.too_many_undecided(int(limit * 1000), 1000, 900, limit))
        self.assertIn('the limit is', fuzz.too_many_undecided(int(limit * 1000) + 1, 1000, 900, limit))
        self.assertTrue(fuzz.too_many_undecided(0, 1000, 0, limit))


if __name__ == '__main__':
    unittest.main()
