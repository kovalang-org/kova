"""Compare release instruction counts: python3 tools/zero_cost/check.py KOVA."""
from pathlib import Path
import subprocess
import sys
import tempfile

PAIRS = Path(__file__).resolve().parent
sys.path.insert(0, str(PAIRS.parent))
from gate.extras import call  # noqa: E402
from kova_output import executable_path  # noqa: E402


def measure(qemu, binary, side):
    # One trace per guest instruction, without disassembly. Subtract a short
    # run so that startup and setting up the input don't dilute the difference.
    counts, answers = [], []
    for size in ('x', 'xx'):
        run = subprocess.run([qemu, '-one-insn-per-tb', '-d', 'exec,nochain', binary, size, side],
                             capture_output=True, timeout=10)
        if run.returncode:
            sys.exit(f'FAIL {qemu} {binary.name} {side}: {run.stderr[-500:]}')
        counts.append(run.stderr.count(b'Trace '))
        if not counts[-1] or not run.stdout:
            sys.exit(f'FAIL {binary}: missing trace or answer')
        answers.append(run.stdout)
    return counts[1] - counts[0], answers


def check(kova, out):
    sources = sorted(PAIRS.glob('*.kova'))
    if not sources:
        sys.exit('FAIL no instruction pairs')
    failed = False
    for target, qemu in [('linux-x86_64', 'qemu-x86_64'), ('linux-arm64', 'qemu-aarch64')]:
        for source in sources:
            built = call([kova, 'build', '--release', f'--target={target}', f'--out-dir={out}', source],
                         Path.cwd(), None, stdout=subprocess.PIPE)
            binary = executable_path(built.stdout, Path.cwd())
            a, x = measure(qemu, binary, 'a')
            b, y = measure(qemu, binary, 'b')
            reason = ''
            if x != y:
                reason = f'answers differ: {x} vs {y}'
            elif x[0] == x[1] or min(a, b) < 1000:
                # Even the smallest pair visits hundreds of additional elements.
                reason = 'unchanged answer or too little work; check for a dead loop'
            elif a > b * 1.02:
                reason = 'over 2%: fix the compiler, not the idiomatic code'
            print('FAIL' if reason else 'ok', target, source.stem, f'idiom {a} vs manual {b}', reason, flush=True)
            failed |= bool(reason)
    return failed


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as work:
        sys.exit(check(sys.argv[1], Path(work)))
