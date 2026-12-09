"""Decode the compiler’s selected instructions and count allocator traffic."""

from dataclasses import dataclass, fields
import json
import os
from pathlib import Path
import re
import subprocess as sp

FLAG = '--internal-spills='
COLUMNS = ('W loop stores', 'W loop reloads', 'W loop reg moves', 'W loop insns', 'Share of W loop insns')

@dataclass
class Counts:
    stores: int = 0
    reloads: int = 0
    moves: int = 0
    insns: int = 0
    frame: int = 0

    def add(self, other, weight=1):
        for f in fields(self):
            setattr(self, f.name, getattr(self, f.name) + weight * getattr(other, f.name))

    def cells(self):
        share = f'{100 * (self.stores + self.reloads + self.moves) / self.insns:.2f}%' if self.insns else '—'
        return self.stores, self.reloads, self.moves, self.insns, share


MOV = {'mov', 'movabs', 'movd', 'movq', 'movdqa', 'movdqu', 'movaps', 'movups',
       'movapd', 'movupd', 'movss', 'movsd', 'movlps', 'movhps', 'movlpd', 'movhpd'}
LOAD = {'add', 'and', 'cmp', 'imul', 'movbe', 'movsx', 'movsxd', 'movzx', 'or', 'sub', 'test', 'xor'}
REG = re.compile(r'(?:r(?:[89]|1[0-5])[bwd]?|[re]?(?:ax|bx|cx|dx|sp|bp|si|di)|[abcd][hl]|[sb]pl|[sd]il|xmm\d+)')
FRAME_MEMORY = re.compile(r'\[(?:rbp|rsp)(?=[+*\]\-])')
FRAME = re.compile(r'\[rbp-(0x[0-9a-f]+)\]$')
REX = re.compile(r'rex(?:\.[A-Z]+)?')
XMM_XOR = re.compile(r'xorps\s+(xmm(?:[0-9]|1[0-5]))\s*,\s*(xmm(?:[0-9]|1[0-5]))')
INSN = re.compile(r'^\s*([0-9a-f]+):\t([0-9a-f ]+)\t(.+)')


def classify(text, slots):
    """Classify an Intel-syntax instruction, using only allocator-owned slots."""
    op, *args = text.split(maxsplit=1)
    if REX.fullmatch(op) and args:
        op, *args = args[0].split(maxsplit=1)
    operands = [part.strip() for part in args[0].split('#', 1)[0].split(',')] if args else []
    result = Counts(insns=1)
    if (op in MOV or op == 'xchg') and len(operands) == 2 and operands[0] != operands[1] and all(REG.fullmatch(x) for x in operands):
        # Count instructions spent on register moves, including exchanges.
        result.moves = 1
    if op in ('lea', 'nop', 'nopw', 'nopl', 'data16'):
        return result
    result.frame = sum(bool(FRAME_MEMORY.search(arg)) for arg in operands)
    for i, operand in enumerate(operands):
        match = FRAME.search(operand)
        if not match or -int(match[1], 16) not in slots:
            continue
        if op in MOV:
            if i == 0:
                result.stores = 1
            else:
                result.reloads = 1
        elif op in LOAD and (i != 0 or op in ('cmp', 'test')):
            result.reloads = 1  # Includes a reload folded into an ALU instruction.
        else:
            raise ValueError(f'unclassified spill access: {text}')
    return result


def xmm_swap(rows):
    # objdump decodes REX.R/B into the register names. The emitter writes A,B; B,A; A,B.
    if len(rows) != 3:
        return False
    a, b, c = (XMM_XOR.fullmatch(text) for _, _, text in rows)
    return bool(a and b and c and a[1] != a[2] and a.groups() == (b[2], b[1]) == c.groups())


def count_body(body, code_size, decoded):
    slots = {off for s in body['slots'] for off in range(s['offset'], s['offset'] + s['bytes'])}
    blocks = body['blocks']
    edits = {edit['offset']: edit['kind'] for edit in body.get('edits', [])}
    i = at = loop_frame = swap_end = 0
    plain, weighted, loop = Counts(), Counts(), Counts()
    per_block = [Counts() for _ in blocks]
    for j, (start, size, text) in enumerate(decoded):
        end = start + size
        if start != at or end > code_size or text.startswith(('.byte', '(bad)')) or REX.fullmatch(text):
            raise ValueError(f'bad decode at byte {at} of {body["symbol"]}: {text}')
        at = end
        while i < len(blocks) and blocks[i]['end'] <= start:
            i += 1
        weight = 1
        counts = classify(text, slots)
        span_end = end
        if kind := edits.pop(start, None):
            if getattr(counts, {'spill': 'stores', 'reload': 'reloads', 'move': 'moves'}[kind]) != 1:
                if kind != 'move' or j < swap_end or not xmm_swap(decoded[j:j + 3]):
                    raise ValueError(f'{body["symbol"]}: edit {kind} does not match {text}')
                swap_end = j + 3
                last_start, last_size, _ = decoded[j + 2]
                span_end = last_start + last_size
        if j < swap_end:
            counts.moves = 1  # One edit, but three instructions spent on the swap.
        if i < len(blocks) and span_end > blocks[i]['start']:
            b = blocks[i]
            if start < b['start'] or span_end > b['end']:
                what = 'swap' if span_end != end else 'instruction'
                raise ValueError(f'{what} straddles block {b["id"]} of {body["symbol"]}')
            weight = b['weight']
            per_block[i].add(counts)
        plain.add(counts)
        weighted.add(counts, weight)
        if weight > 1:
            loop.add(counts, weight)
            loop_frame += counts.frame
    if edits:
        raise ValueError(f'edit does not start at an instruction in {body["symbol"]}: {edits}')
    if at != code_size:
        raise ValueError(f'truncated decode for {body["symbol"]}: {at}/{code_size} bytes')
    loop.frame = loop_frame
    return {**body, 'static': vars(plain), 'weighted': vars(weighted), 'loop': vars(loop),
            'blocks': [dict(b, **vars(c)) for b, c in zip(blocks, per_block)]}


def decode(raw, blob, functions):
    """Decode all bodies in one objdump invocation. Each boundary must decode exactly."""
    records = [json.loads(line) for line in raw.read_text().splitlines()]
    if len(records) < 2 or records[-1] is not None or None in records[:-1]:
        raise ValueError(f'{raw}: missing bodies or completion row')
    codes = [bytes.fromhex(r['code']) for r in records[:-1]]
    blob.write_bytes(b''.join(codes))
    cmd = ['objdump', '-b', 'binary', '-m', 'i386:x86-64', '-Mintel', '-D', '-z', '-w', '--insn-width=16', blob]
    total = Counts()
    base = 0
    with functions.open('w') as out, sp.Popen(cmd, stdout=sp.PIPE, text=True, env=dict(os.environ, LC_ALL='C')) as disasm:
        # On a decode error close the pipe before waiting, so objdump cannot block.
        def instructions():
            for line in disasm.stdout:
                if m := INSN.match(line):
                    yield int(m[1], 16), len(bytes.fromhex(m[2])), m[3].strip()

        insns = instructions()
        row = next(insns, None)
        try:
            for record, code in zip(records[:-1], codes, strict=True):
                decoded = []
                while row is not None and row[0] < base + len(code):
                    decoded.append((row[0] - base, *row[1:]))
                    row = next(insns, None)
                result = count_body(record['body'], len(code), decoded)
                total.add(Counts(**result['loop']))
                print(json.dumps(result), file=out)
                base += len(code)
            if row is not None:
                raise ValueError(f'{raw}: extra instructions after the last body')
        finally:
            disasm.stdout.close()
        if disasm.wait():
            raise sp.CalledProcessError(disasm.returncode, cmd)
    return total
