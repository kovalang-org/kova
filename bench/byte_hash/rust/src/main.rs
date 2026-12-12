use std::time::Instant;

const RECORDS: usize = 5000;
const RECORD: usize = 1024;
const PASSES: u128 = 50;
const PRIME_1: u64 = 0x9E37_79B1_85EB_CA87;
const PRIME_2: u64 = 0xC2B2_AE3D_27D4_EB4F;

fn round(acc: u64, word: u64) -> u64 {
    acc.wrapping_add(word.wrapping_mul(PRIME_2))
        .rotate_left(31)
        .wrapping_mul(PRIME_1)
}

fn shifts(b: [u8; 8]) -> u64 {
    b[0] as u64
        | (b[1] as u64) << 8
        | (b[2] as u64) << 16
        | (b[3] as u64) << 24
        | (b[4] as u64) << 32
        | (b[5] as u64) << 40
        | (b[6] as u64) << 48
        | (b[7] as u64) << 56
}

fn hash(record: &[u8], load: impl Fn([u8; 8]) -> u64) -> u64 {
    let mut a = PRIME_1.wrapping_add(PRIME_2);
    let mut b = PRIME_2;
    let mut c = 0;
    let mut d = PRIME_1.wrapping_neg();
    for block in record.chunks_exact(32) {
        a = round(a, load(block[..8].try_into().unwrap()));
        b = round(b, load(block[8..16].try_into().unwrap()));
        c = round(c, load(block[16..24].try_into().unwrap()));
        d = round(d, load(block[24..32].try_into().unwrap()));
    }
    a.rotate_left(1)
        .wrapping_add(b.rotate_left(7))
        .wrapping_add(c.rotate_left(12))
        .wrapping_add(d.rotate_left(18))
}

fn main() {
    let mut data = vec![0u8; RECORDS * RECORD];
    let mut seed = 7u64;
    for byte in &mut data {
        seed = seed
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        *byte = (seed >> 56) as u8;
    }
    let by_hand = std::env::args().nth(1).as_deref() == Some("shifts");
    let start = Instant::now();
    let mut check = 0u64;
    for _ in 0..PASSES {
        for record in data.chunks_exact(RECORD) {
            let h = if by_hand {
                hash(record, shifts)
            } else {
                hash(record, u64::from_le_bytes)
            };
            check = check.wrapping_mul(31).wrapping_add(h);
        }
    }
    println!("{check} {}", start.elapsed().as_nanos() / PASSES);
}
