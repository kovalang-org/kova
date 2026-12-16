#!/usr/bin/env python3
"""Linux x86-64, from any cwd: nice -n 10 python3 differential.py SCRATCH

SCRATCH is an empty directory; it retains the test linker and inputs for inspection.
Requires the pinned Zig (assembler, ar and LLD); never used by installed Kova.
"""
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys


def main(scratch):
    here = Path(__file__).resolve().parent
    os.chdir(scratch)
    Path('src').symlink_to(here.parent.parent, target_is_directory=True)
    shutil.copyfile(here / 'driver.zig', 'driver.zig')
    sp.run(['zig', 'build-exe', 'driver.zig', '-femit-bin=./link-kova'], check=True)

    def obj(name, source):
        Path(name + '.S').write_text(source)
        sp.run(['zig', 'cc', '-target', 'x86_64-linux-musl', '-c', name + '.S', '-o', name + '.o'], check=True)
        return name + '.o'

    def archive(name, *members):
        path = name + '.a'
        sp.run(['zig', 'ar', 'rcsD', path, *members], check=True)
        return path

    def fn(name, body):
        return f'.section .text.{name}, "ax", @progbits\n.globl {name}\n{name}:\n{body}\n'

    def root(body):
        return fn('_start', body + '\n  mov %eax,%edi\n  mov $60,%eax\n  syscall')

    def compare(name, expected, *inputs, group_at=None, known_kova=None):
        lld = ['zig', 'ld.lld', '-static', '--gc-sections', '-s', '-o']

        def check(command, suffix, args, want):
            output = f'{name}-{suffix}'
            link = sp.run([*command, output, *args], capture_output=True)
            if isinstance(want, str):
                assert link.returncode != 0 and want.encode() in link.stderr, (link.args, link.stderr)
            else:
                link.check_returncode()
                run = sp.run(['./' + output], capture_output=True)
                assert (run.returncode, run.stdout, run.stderr) == (want, b'', b''), run

        check(lld, 'zig', inputs, expected)
        if group_at is not None:
            grouped = (*inputs[:group_at], '--start-group', *inputs[group_at:], '--end-group')
            check(lld, 'grouped', grouped, expected)
        check(['./link-kova'], 'link-kova', inputs, expected if known_kova is None else known_kova)
        if known_kova is None:
            print(f'{name}: matched LLD ({expected})', flush=True)
        else:
            print(f'{name}: known divergence (LLD: {expected}; Kova: {known_kova})', flush=True)

    y = obj('y', fn('y', 'mov $9,%eax; ret'))
    xy = obj('xy', fn('x', 'ret') + fn('y', 'mov $42,%eax; ret'))
    for name, body in [('root_xy', 'call x; call y'), ('root_yx', 'call y; call x')]:
        start = obj(name, root(body))
        compare(name + '_y_first', 'duplicate symbol: y', start, archive(name + '_y_xy', y, xy))
        compare(name + '_xy_first', 42, start, archive(name + '_xy_y', xy, y))
        compare(name + '_split', 'duplicate symbol: y', start, archive('only_y', y), archive('only_xy', xy), group_at=1)

    # A late member pulls a lazy member, whose own import must be satisfied
    # before the late member's next import (which the same provider defines).
    a = obj('a', fn('a', 'jmp b'))
    bc = obj('bc', fn('b', 'ret') + fn('c', 'mov $42,%eax; ret'))
    c = obj('c', fn('c', 'mov $9,%eax; ret'))
    late = obj('late', fn('late', 'call a; jmp c'))
    start = obj('start_late', root('call late'))
    compare('depth_first', 42, start, archive('backward', a, bc, c, late))
    compare('cross_archive', 42, start, archive('earlier', a, bc, c), archive('later', late), group_at=1)

    provider = archive('strong', obj('strong', fn('answer', 'mov $42,%eax; ret') + fn('anchor', 'ret')))
    weak_def = obj('weak_def', fn('answer', 'mov $9,%eax; ret').replace('.globl', '.weak'))
    compare('weak_definition_blocks_archive', 9, obj('use_answer', root('call answer')), weak_def, provider)
    compare('extracted_strong_replaces_weak', 42, obj('use_anchor', root('call anchor; call answer')), weak_def, provider)
    weak_use = obj('weak_use', root('mov $answer,%eax; test %eax,%eax; setne %al; movzbl %al,%eax') + '\n.weak answer\n')
    compare('undefined_weak_does_not_extract', 0, weak_use, provider)
    late_weak = obj('late_weak', fn('late_weak', 'mov $answer,%eax; test %eax,%eax; setne %al; movzbl %al,%eax; ret') + '.weak answer\n')
    compare('undefined_weak_does_not_extract_backward', 0, obj('use_late_weak', root('call late_weak')),
            provider, archive('late_weak', late_weak), group_at=1)

    def grouped(anchor, digit):
        return fn(anchor, 'ret') + f'''
.section .text.pick,"axG",@progbits,pick,comdat
.globl pick
pick: mov ${digit * 100},%eax; ret
.section .text.ctor,"ax",@progbits
ctor: mov result(%rip),%eax; imul $10,%eax; add ${digit},%eax
      mov %eax,result(%rip); ret
.section .init_array.100,"aw",@init_array
.p2align 3
.quad ctor
'''
    start = obj('start_group', root('''
  call y; call x
  lea __init_array_start(%rip),%r12
  lea __init_array_end(%rip),%r13
1: cmp %r13,%r12; je 2f
  call *(%r12); add $8,%r12; jmp 1b
2: call pick; add result(%rip),%eax
''') + '.bss\n.globl result\n.p2align 2\nresult: .zero 4\n')
    x = obj('group_x', grouped('x', 1))
    y = obj('group_y', grouped('y', 2))
    compare('comdat_and_ctors_xy', 112, start, archive('group_xy', x, y))
    compare('comdat_and_ctors_yx', 221, start, archive('group_yx', y, x))

    # LLD publishes non-prevailing COMDAT definitions during discovery and
    # diagnoses references to them afterwards. Kova discards them immediately
    # and wrongly lets a later lazy definition satisfy the same reference.
    prevailing = obj('prevailing', '.section .text.pick,"axG",@progbits,pick,comdat\n.globl pick\npick: ret\n')
    losing = obj('losing', '''
.section .text.pick,"axG",@progbits,pick,comdat
.globl pick, only_loser
pick:
only_loser: mov $9,%eax; ret
''')
    alternate = obj('alternate', fn('only_loser', 'mov $42,%eax; ret'))
    compare('discarded_definition_blocks_archive', 'relocation refers to a symbol in a discarded section: only_loser',
            obj('use_loser', root('call only_loser')), prevailing, archive('comdat_loser', losing, alternate),
            group_at=2, known_kova=42)

    # Abs64 with an interior addend. PC32 uses a
    # named symbol and an instruction with an immediate after the field.
    dead = 'should not appear in either linked image'
    strings = obj('strings', root('''
  cmpb $42,live_first(%rip); jne 1f
  mov ptr(%rip),%rax; movzbl (%rax),%eax; jmp 2f
1: xor %eax,%eax
2:
''') + f'''
.section .rodata.str1.1,"aMS",@progbits,1
.globl live_first
live_first: .asciz "*first live string"
.section .rodata.str1.1.last,"aMS",@progbits,1
.asciz "{dead}"
.Llast: .asciz "a*"
.section .rodata.ptr,"a",@progbits
.p2align 3
ptr: .quad .Llast + 1
''')
    compare('string_gc', 42, strings)
    for output in ('string_gc-zig', 'string_gc-link-kova'):
        assert dead.encode() not in Path(output).read_bytes(), output

    # The ELF section symbol's addend selects the second code unit of the
    # live string, whose start must remain aligned. Only discarded sections
    # reference the leading or trailing strings.
    wide = obj('wide', root('''
  mov wide_ptr(%rip),%rax
  sub $2,%rax
  test $15,%al; jne 1f
  movzwl 2(%rax),%eax; jmp 2f
1: xor %eax,%eax
2:
''') + '''
.section .rodata.str2.16,"aMS",@progbits,2
.p2align 4
.Lwide_debug: .short 0x4445,0x4247,0
.p2align 4,0
.Lwide_live: .short 0x102,42,0
.Lwide_nonalloc: .short 0x4f4e,0x4c41,0x434c,0
.section .rodata.wide_ptr,"a",@progbits
wide_ptr: .quad .rodata.str2.16 + 18
.section .debug_test,"",@progbits
.quad .Lwide_debug
.section .nonalloc_test,"",@progbits
.quad .Lwide_nonalloc
''')
    compare('aligned_wide_strings', 42, wide)
    for output in ('aligned_wide_strings-zig', 'aligned_wide_strings-link-kova'):
        data = Path(output).read_bytes()
        assert b'EDGB' not in data and b'NOALLC' not in data, output


if __name__ == '__main__':
    main(sys.argv[1])
