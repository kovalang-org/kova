"""Counter tests with known x86 instructions and allocator metadata."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import spills


class SpillTest(unittest.TestCase):
    def test_decode_and_weight_actual_instructions(self):
        # The bookends (push rbp, ret) are outside the lowered blocks.
        # Depth 1: a spill store, an unrelated frame local, a GPR move.
        # Depth 2: a vector reload at spill+16, a folded reload, a GPR/XMM move.
        code = ('55' '488945f8' '488b45f0' '4889c3' '660f6f45e0' '480345f8' '66480f6ec0' 'c3')
        body = dict(symbol='f', slots=[dict(offset=-8, bytes=8), dict(offset=-48, bytes=32)],
                    blocks=[dict(id=1, start=1, end=12, weight=8), dict(id=2, start=12, end=26, weight=64)])
        with TemporaryDirectory() as folder:
            root = Path(folder)
            raw, blob, funcs = (root / n for n in ('selected.jsonl', 'selected.bin', 'functions.jsonl'))
            raw.write_text(json.dumps(dict(code=code, body=body)) + '\nnull\n')
            result = spills.decode(raw, blob, funcs)
            self.assertEqual(result, spills.Counts(stores=8, reloads=128, moves=72, insns=216, frame=4))
            row = json.loads(funcs.read_text())
            self.assertEqual(row['static'], dict(stores=1, reloads=2, moves=2, insns=8, frame=4))
            self.assertEqual(row['weighted']['insns'], 218)
            self.assertEqual(result.cells()[-1], '96.30%')
            raw.write_text(json.dumps(dict(code=code, body=body)) + '\n')
            with self.assertRaisesRegex(ValueError, 'completion row'):
                spills.decode(raw, blob, funcs)

    def test_register_swap_counts_as_one_move_instruction(self):
        # objdump's Intel syntax prints the accumulator encoding with ax/eax last.
        code = '4887c8' '91' '6691'  # xchg rax,rcx; xchg ecx,eax; xchg cx,ax
        body = dict(symbol='swap', slots=[], blocks=[dict(id=1, start=0, end=6, weight=8)],
                    edits=[dict(offset=at, kind='move') for at in (0, 3, 4)])
        with TemporaryDirectory() as folder:
            raw, blob, funcs = (Path(folder) / n for n in ('selected.jsonl', 'selected.bin', 'functions.jsonl'))
            raw.write_text(json.dumps(dict(code=code, body=body)) + '\nnull\n')
            self.assertEqual(spills.decode(raw, blob, funcs), spills.Counts(moves=24, insns=24))
            self.assertEqual(json.loads(funcs.read_text())['static'], vars(spills.Counts(moves=3, insns=3)))

    def test_xmm_swap_counts_its_three_instructions_only_at_a_move_edit(self):
        for first, second in [('0f57c1', '0f57c8'),          # xmm0,xmm1 and reverse (no REX)
                              ('410f57c7', '440f57f8'),      # xmm0,xmm15 and reverse (REX.B / REX.R)
                              ('440f57f8', '410f57c7'),      # same registers, other starting direction
                              ('450f57c7', '450f57f8')]:     # xmm8,xmm15 and reverse (REX.RB)
            with self.subTest(first=first, second=second), TemporaryDirectory() as folder:
                code = (first + second + first) * 2
                body = dict(symbol='swap', slots=[], blocks=[dict(id=1, start=0, end=len(code) // 2, weight=8)],
                            edits=[dict(offset=0, kind='move')])
                raw, blob, funcs = (Path(folder) / n for n in ('selected.jsonl', 'selected.bin', 'functions.jsonl'))
                raw.write_text(json.dumps(dict(code=code, body=body)) + '\nnull\n')
                self.assertEqual(spills.decode(raw, blob, funcs), spills.Counts(moves=24, insns=48))
                self.assertEqual(json.loads(funcs.read_text())['static'], vars(spills.Counts(moves=3, insns=6)))

    def test_xorps_does_not_satisfy_an_unrelated_edit(self):
        swap = [(0, 3, 'xorps xmm0,xmm1'), (3, 3, 'xorps xmm1,xmm0'), (6, 3, 'xorps xmm0,xmm1')]
        for kind, decoded in [('move', swap[:1]), ('move', swap[:2]),
                              ('move', swap[:2] + [(6, 3, 'xorps xmm0,xmm2')]),
                              ('move', swap[:1] + [(3, 1, 'nop'), (4, 3, swap[1][2]), (7, 3, swap[2][2])]),
                              ('move', [(i, 3, 'xorps xmm0,xmm0') for i in (0, 3, 6)]),
                              ('spill', swap), ('reload', swap)]:
            with self.subTest(kind=kind, decoded=decoded):
                body = dict(symbol='swap', slots=[], blocks=[], edits=[dict(offset=0, kind=kind)])
                with self.assertRaisesRegex(ValueError, f'edit {kind} does not match xorps'):
                    spills.count_body(body, sum(size for _, size, _ in decoded), decoded)

    def test_xmm_swap_cannot_span_blocks_or_edits(self):
        swap = [(0, 3, 'xorps xmm0,xmm1'), (3, 3, 'xorps xmm1,xmm0'), (6, 3, 'xorps xmm0,xmm1')]
        body = dict(symbol='swap', slots=[], edits=[dict(offset=0, kind='move')],
                    blocks=[dict(id=1, start=0, end=6, weight=1), dict(id=2, start=6, end=9, weight=8)])
        with self.assertRaisesRegex(ValueError, 'swap straddles block'):
            spills.count_body(body, 9, swap)
        body['blocks'] = [dict(id=1, start=0, end=9, weight=8)]
        for kind in ('move', 'spill', 'reload'):
            with self.subTest(kind=kind), self.assertRaisesRegex(ValueError, f'edit {kind} does not match xorps'):
                spills.count_body(dict(body, edits=body['edits'] + [dict(offset=3, kind=kind)]), 9, swap)

    def test_xorps_spill_access_is_not_a_swap_or_folded_reload(self):
        first = (0, 3, 'xorps xmm0,xmm1')
        memory_xor = (3, 4, 'xorps xmm1,XMMWORD PTR [rbp-0x10]')
        body = dict(symbol='swap', slots=[dict(offset=-16, bytes=16)], blocks=[])
        decoded = [first, memory_xor, (7, 3, first[2])]
        with self.assertRaisesRegex(ValueError, 'unclassified spill access'):
            spills.count_body(body, 10, decoded)
        with self.assertRaisesRegex(ValueError, 'edit move does not match xorps'):
            spills.count_body(dict(body, edits=[dict(offset=0, kind='move')]), 10, decoded)

    def test_register_exchange_does_not_satisfy_a_spill_or_reload_edit(self):
        for kind in ('spill', 'reload'):
            with self.subTest(kind=kind):
                body = dict(symbol='swap', slots=[], blocks=[], edits=[dict(offset=0, kind=kind)])
                with self.assertRaisesRegex(ValueError, f'edit {kind} does not match xchg'):
                    spills.count_body(body, 3, [(0, 3, 'xchg rax,rcx')])

    def test_memory_exchange_is_not_a_register_move(self):
        for text in ('xchg QWORD PTR [rbp-0x8],rax', 'lock xchg QWORD PTR [rbp-0x8],rax'):
            with self.subTest(text=text):
                self.assertEqual(spills.classify(text, set()), spills.Counts(insns=1, frame=1))
                with self.assertRaisesRegex(ValueError, 'unclassified spill access'):
                    spills.classify(text, {-8})
        body = dict(symbol='swap', slots=[], blocks=[], edits=[dict(offset=0, kind='move')])
        with self.assertRaisesRegex(ValueError, 'edit move does not match xchg'):
            spills.count_body(body, 4, [(0, 4, 'xchg QWORD PTR [rbp-0x8],rax')])

    def test_distinguishes_moves_from_address_and_conversion(self):
        for text in ('lea rax,[rbp-0x8]', 'movabs rax,0x8', 'mov eax,eax', 'movzx rax,al', 'cmove rax,rbx'):
            with self.subTest(text=text):
                self.assertEqual(spills.classify(text, {-8}), spills.Counts(insns=1))
        self.assertEqual(spills.classify('rex mov BYTE PTR [rbp-0x8],sil', {-8}), spills.Counts(stores=1, insns=1, frame=1))
        self.assertEqual(spills.Counts().cells()[-1], '—')
