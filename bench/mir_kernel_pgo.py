#!/usr/bin/env python3
"""Train the LLVM replay using the runtime names resolved by the oracle linker."""
import argparse
import os
from pathlib import Path
import re
import shlex
import shutil
import struct
import subprocess as sp
import sys


HEAD = 7459365612031
TAIL = 9459365612031
FORTIFY = '''/* Fedora's profiling archive uses these two glibc fortify veneers.
 * Link musl's equivalent stdio calls instead, for the training binary only. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
int __vfprintf_chk(FILE *fp, int flag, const char *fmt, va_list ap) {
    (void)flag; return vfprintf(fp, fmt, ap);
}
int __vsnprintf_chk(char *buf, size_t n, int flag, size_t capacity, const char *fmt, va_list ap) {
    (void)flag; if (n > capacity) abort(); return vsnprintf(buf, n, fmt, ap);
}
'''
LABEL = r'kova\.\d+'


def map_clang(args):
    i = args.index('-c') + 1
    ir = Path(args[i])
    text = ir.read_text()
    # Keep a table of import addresses in a throwaway oracle link. The
    # oracle resolves the generated labels; this image is never executed.
    names = re.findall(r'^declare [^@\n]+@(' + LABEL + r')\(', text, re.M)
    Path('map.names').write_text('\n'.join(names) + '\n')
    head, sep, tail = text.partition('b0:\n')
    assert sep
    refs = [f'ptr inttoptr (i64 {HEAD} to ptr)', *[f'ptr @{n}' for n in names],
            f'ptr inttoptr (i64 {TAIL} to ptr)']
    text = head + sep + '  %pilot.map = load volatile i64, ptr @.pilot.map, align 8\n' + tail
    text += f'\n@.pilot.map = private constant [{len(refs)} x ptr] [{", ".join(refs)}]\n'
    args[i] += '.map.ll'
    Path(args[i]).write_text(text)
    os.execv(os.environ['PILOT_CLANG'], ['clang', *args])


def mac_bindings(data):
    off = 32
    base = chain = None
    for _ in range(struct.unpack_from('<I', data, 16)[0]):
        cmd, n = struct.unpack_from('<II', data, off)
        if cmd == 0x19 and data[off+8:off+24].rstrip(b'\0') == b'__TEXT':
            base, = struct.unpack_from('<Q', data, off+24)
        if cmd == 0x80000034:
            chain, = struct.unpack_from('<I', data, off+8)
        off += n
    assert base is not None and chain is not None
    version, _, imps, strings, count, fmt, symfmt = struct.unpack_from('<7I', data, chain)
    assert (version, fmt, symfmt) == (0, 1, 0)
    imports = []
    for k in range(count):
        record, = struct.unpack_from('<I', data, chain + imps + 4 * k)
        pos = chain + strings + (record >> 9)
        imports.append(data[pos:data.index(b'\0', pos)].decode())
    return base, imports


def symbol_map(binary, names, mac):
    data = binary.read_bytes()
    at = data.index(struct.pack('<Q', HEAD)) + 8
    *entries, tail = struct.unpack_from(f'<{len(names) + 1}Q', data, at)
    assert tail == TAIL
    syms = {}
    for line in sp.check_output(['nm', '-n', str(binary)], text=True).splitlines():
        w = line.split()
        if len(w) == 3 and w[1] in ('T', 't', 'W'):
            syms.setdefault(int(w[0], 16), []).append(w[2])
    prefix = '_' if mac else ''
    mapping = {prefix + 'kova.1': prefix + 'main'}
    base, imports = mac_bindings(data) if mac else (0, [])
    for name, word in zip(names, entries):
        if mac and word >> 63:
            assert not ((word >> 24) & 255)
            symbol = imports[word & 0xffffff]
        else:
            addr = base + (word & ((1 << 36) - 1)) if mac else word
            choices = syms[addr]
            symbol = next((x for x in choices if x.startswith(prefix + 'kova_')), choices[0])
        mapping[prefix + name] = symbol
    return mapping


def main():
    from core_llvm import ROOT, build_command

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('out', type=Path, help='fresh build directory')
    p.add_argument('--kova', type=Path, required=True)
    p.add_argument('--profdata', type=Path, required=True)
    p.add_argument('--train', type=Path, nargs='+', required=True, help='MIR tapes with expected .out files')
    args = p.parse_args()
    kova, out, profdata = [x.absolute() for x in (args.kova, args.out, args.profdata)]
    fixture = ROOT / 'compiler/pilots/mir_kernel'
    mac = sys.platform == 'darwin'
    clang = shutil.which('clang')
    if clang is None:
        p.error('clang is not on PATH')
    env = dict(os.environ, KOVA_CACHE='0', PILOT_CLANG=clang, KOVA_INTERNAL_LLVM_IR='core.ll',
               SOURCE_DATE_EPOCH='1')
    out.mkdir()
    source = Path(__file__).resolve()
    mapped = out / 'address-clang'
    mapped.write_text(f'#!/bin/sh\nexec {shlex.join([sys.executable, str(source), "--map-clang"])} "$@"\n')
    mapped.chmod(0o755)

    def lane(name, wrapper):
        d = out / name
        d.mkdir()
        with (d / 'build.log').open('wb') as log:
            command = build_command(kova, fixture, oracle=True, release=True)
            command.insert(-1, '--internal-symbols')
            sp.run(command, cwd=d,
                   env=dict(env, KOVA_INTERNAL_LLVM_CLANG=str(wrapper)), stdout=log, stderr=sp.STDOUT, check=True)
        return d

    plain = lane('llvm', clang)
    # Link only the training image outside the oracle, which intentionally
    # refuses profiler symbols. Train on the original IR, not the map probe.
    mapped_lane = lane('map', mapped)
    ir = plain / 'core.ll'
    assert ir.read_bytes() == (mapped_lane / 'core.ll').read_bytes()
    mapping = symbol_map(mapped_lane / 'mir_kernel', (mapped_lane / 'map.names').read_text().split(), mac)
    opt = ['-O2','-target',re.search(r'^target triple = "([^"\n]+)',ir.read_text(),re.M)[1],
           '-fno-unwind-tables','-fno-asynchronous-unwind-tables','-fno-stack-protector']
    gen = [clang,*opt,'-fprofile-generate','-mllvm','-vp-counters-per-site=32','-x','ir','core.ll']
    d = out / 'training'
    d.mkdir()
    shutil.copyfile(ir, d / 'core.ll')
    lib = kova.parent/'kova-runtime'/('aarch64-macos' if mac else 'x86_64-linux-musl')
    archives = [lib/'libkova-runtime-release-threads.a',lib/'libkova-std.a']
    if mac:
        sp.run([*gen, '-S', '-o', 'gen.s'], cwd=d, check=True)
        asm = (d/'gen.s').read_text()
        (d/'link.s').write_text(re.sub(r'(?<![\w.])_'+LABEL+r'(?![\w.])', lambda m: mapping.get(m[0],m[0]), asm))
        sdk = sp.check_output(['/usr/bin/xcrun','--show-sdk-path'],text=True).strip()
        sp.run([clang,*opt[1:3],'-isysroot',sdk,'-fprofile-generate','-o','mir_kernel','link.s',*archives],cwd=d,check=True)
    else:
        sp.run([*gen,'-fno-pic','-ffunction-sections','-fdata-sections','-c','-o','gen.o'],cwd=d,check=True)
        sym = d / 'redefine'
        sym.write_text(''.join(f'{a} {b}\n' for a,b in mapping.items()))
        sp.run(['objcopy',f'--redefine-syms={sym}','gen.o','link.o'],cwd=d,check=True)
        resource = Path(sp.check_output([clang,'--print-resource-dir'],text=True).strip())
        rt, = resource.glob('lib/*/libclang_rt.profile.a')
        sp.run(['cc', '-x', 'c', '-c', '-', '-o', 'fortify.o'], input=FORTIFY, text=True, cwd=d, check=True)
        archives += [lib/f'lib{n}.a' for n in ('kova-heap','zigc','c','compiler_rt')]
        sp.run(['ld.lld','-static','--gc-sections','-u','__llvm_profile_runtime','-o','mir_kernel',
                lib/'crt1.o','link.o','fortify.o','--start-group',rt,*archives,'--end-group'],cwd=d,check=True)
    raws = []
    for i, tape in enumerate(args.train):
        raw = d / f'{i}.profraw'
        raws.append(raw)
        receipt = d / f'{i}.out'
        with receipt.open('wb') as f:
            sp.run([d / 'mir_kernel', tape.absolute(), '8'],
                   env=dict(env, LLVM_PROFILE_FILE=str(raw)), stdout=f, check=True)
        sp.run(['cmp', receipt, str(tape) + '.out'], check=True)
    profile = d / 'use.profdata'
    sp.run([profdata, 'merge', *raws, '-o', profile], check=True)
    use = out/'use-clang'
    use.write_text('#!/bin/sh\nexec '+shlex.join([clang,f'-fprofile-use={profile}',
                   '-Werror=profile-instr-out-of-date','-Werror=profile-instr-unprofiled'])+' "$@"\n')
    use.chmod(0o755)
    pgo = lane('pgo', use)
    assert (pgo/'core.ll').read_bytes()==ir.read_bytes()


if __name__ == '__main__':
    if sys.argv[1:2] == ['--map-clang']:
        map_clang(sys.argv[2:])
    main()
