# CRC-32 with checked CPU calls

This example uses row zero of `IEEE` in [tables.kova](../lib/std/checksum/tables.kova). It illustrates optional CPU instructions, not a second public API. The [ARM implementation](../lib/std/checksum/streams.kova) uses four independent CRC chains, as does x86-64 for CRC-32C. Each starts at zero except the first, which starts at `state`. To append a chain, advance the preceding register across that many zero bytes and XOR in the new chain's register. [The generator](../tools/crc_kova.py) writes the loops and their shift tables together: eight rows of sixteen entries per shift, one per nibble, so both shift lengths together take 1 KiB per polynomial. On x86-64 [the implementation](../lib/std/checksum/ieee.kova) overlaps four streams, then advances each to the end of the group independently. It reduces by multiplying by the inverse of the reflected polynomial modulo x^128. The single stream below shows the original fold and Barrett reduction (Copyright 2015 The Chromium Authors, [license](../lib/std/checksum/LICENSE-CHROMIUM)).

```kova
import std::cpu::arm64
import std::cpu::x86_64

pub fn crc32(bytes: []u8) u32 {
    return ~update_ieee(u32.MAX, bytes)
}

fn update_ieee(state: u32, bytes: []u8) u32 {
    if arm64::has_crc32() {
        return arm_ieee(state, bytes)
    }
    if bytes.len() >= 16 {
        if x86_64::has_pclmul() {
            return x86_ieee(state, bytes)
        }
    }
    return by_table(state, bytes)
}

fn by_table(state: u32, bytes: []u8) u32 {
    var crc: u32 = state
    for b in bytes {
        let index: u8 = u8.wrap(crc) ^ b
        crc = (crc >> 8) ^ IEEE[usize(index)]
    }
    return crc
}

#cpu(arm64::crc32)
fn arm_ieee(state: u32, bytes: []u8) u32 {
    var crc: u32 = state
    let whole: usize = bytes.len() - bytes.len() % 8
    for part in bytes[..<whole].chunks(8) {
        crc = arm64::crc32_u64(crc, u64.from_little_endian(part))
    }
    for b in bytes[whole..] {
        crc = arm64::crc32_u8(crc, b)
    }
    return crc
}

fn block(part: []u8) u64x2 {
    return u64x2.load([u64.from_little_endian(part[..<8]), u64.from_little_endian(part[8..])])
}

#cpu(x86_64::pclmul)
fn x86_ieee(state: u32, bytes: []u8) u32 {
    let k = u64x2.load([0x01751997D0, 0x00CCAA009E])
    let whole: usize = bytes.len() - bytes.len() % 16
    var x: u64x2 = block(bytes[..<16]) ^ u64x2.load([u64(state), 0])
    for part in bytes[16..<whole].chunks(16) {
        let low: u64x2 = x86_64::clmul_ll(x, k)
        let high: u64x2 = x86_64::clmul_hh(x, k)
        x = low ^ high ^ block(part)
    }
    return by_table(reduce_ieee(x, k), bytes[whole..])
}

#cpu(x86_64::pclmul)
fn reduce_ieee(x: u64x2, k: u64x2) u32 {
    let k5 = u64x2.load([0x0163CD6124, 0])
    let poly = u64x2.load([0x01DB710641, 0x01F7011641])
    let mask = u64x2.load([0xFFFFFFFF, 0])
    var words: [2]u64 = [0, 0]
    x.store(mut words)
    let a: u64x2 = x86_64::clmul_lh(x, k) ^ u64x2.load([words[1], 0])
    a.store(mut words)
    let shifted = u64x2.load([(words[0] >> 32) | (words[1] << 32), words[1] >> 32])
    let b: u64x2 = x86_64::clmul_ll(a & mask, k5) ^ shifted
    let q: u64x2 = x86_64::clmul_lh(b & mask, poly)
    let r: u64x2 = b ^ x86_64::clmul_ll(q & mask, poly)
    r.store(mut words)
    return u32(words[0] >> 32)
}
```

`state` is the uncomplemented register, including between calls. ARM feeds the low byte first. On x86 the instruction called CRC32 uses the wrong polynomial (Castagnoli). Instead lane zero takes the first eight bytes, low byte first. The two products shift the old block by 128 bits modulo the IEEE polynomial before adding the next block by XOR. These use the selectors `0x00` and `0x11`; `lh` is `0x10` (low of the first operand, high of the second). The reduction shifts across lanes, not within each lane. Only the low lane of a masked operand is ever read, so clearing the high lane changes nothing. Bits 32–63 hold the new register. No zero padding: even one extra zero byte can change the result.

## Arithmetic check

The example passed a development build with the proposed marks removed and the instruction calls replaced by ordinary Kova functions. For `clmul`, XOR a shifted copy of the selected right lane for each set bit of the selected left lane, keeping both halves. For ARM, feed each word low byte first, XOR each byte into the register and repeat the reflected `0xEDB88320` bit step eight times. These substitutes test the arguments and arithmetic, not hardware detection or code generation.

For each prefix of bytes `(71*i + 33) mod 256`, lengths 0 through 257, compare the complemented table and ARM results and the x86 dispatcher with Python `zlib.crc32`. Also split each prefix at every position, passing the first update's uncomplemented result to the second. All 33,411 splits matched with x86 enabled, including inputs too short to fold and all 16 tails.
