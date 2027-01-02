use ruint::aliases::U256;

struct Line {
    cents: u64,
    quantity: u16,
    tax_bps: u16,
    voided: bool,
}
impl Line {
    fn charge(&self) -> u128 {
        let rate = 10000 + self.tax_bps as u128;
        self.cents as u128 * self.quantity as u128 * rate
    }
}
fn invoices(seed: u64, rounds: usize) -> u128 {
    let mut lines = Vec::new();
    for i in 0..1024 {
        lines.push(Line {
            cents: seed + i,
            quantity: (i % 19 + 1) as u16,
            tax_bps: (i % 7 * 100) as u16,
            voided: i % 23 == 0,
        });
    }
    let mut total = 0;
    for r in 0..rounds {
        lines[r % 1024].cents += 1;
        for line in &lines {
            if !line.voided {
                total += line.charge();
            }
        }
    }
    total
}
struct Page {
    region: U256,
    active: U256,
    deleted: U256,
}
impl Page {
    fn visible(&self) -> U256 {
        self.region & self.active & !self.deleted
    }
}
fn bitmap(seed: u64, rounds: usize) -> U256 {
    let mut pages = Vec::new();
    let mut x = U256::from(seed);
    for _ in 0..1024 {
        x = x
            .wrapping_mul(U256::from(6364136223846793005u64))
            .wrapping_add(U256::ONE);
        pages.push(Page {
            region: x,
            active: x ^ (x << 13),
            deleted: x >> 9,
        });
    }
    let mut digest = U256::ZERO;
    for r in 0..rounds {
        pages[r % 1024].deleted |= U256::ONE << (r % 256);
        for page in &pages {
            let mask = page.visible();
            if mask != U256::ZERO {
                digest = digest.wrapping_add(mask);
            }
        }
    }
    digest
}
struct Grant {
    cliff: u32,
    rate: u64,
    paid: u128,
}
impl Grant {
    fn vested(&self, height: u32) -> u128 {
        if height < self.cliff {
            return 0;
        }
        ((height - self.cliff) as u128 + 1) * self.rate as u128
    }
}
fn vesting(seed: u64, rounds: usize) -> u128 {
    let mut grants = Vec::new();
    for i in 0..1024 {
        grants.push(Grant {
            cliff: i,
            rate: seed + i as u64,
            paid: 0,
        });
    }
    let mut sent = 0;
    for r in 0..rounds {
        for g in &mut grants {
            let due = g.vested(r.try_into().unwrap());
            if due > g.paid {
                sent += due - g.paid;
                g.paid = due;
            }
        }
    }
    sent
}
fn execute(code: &[u8], input: U256) -> U256 {
    let mut stack = [U256::ZERO; 16];
    stack[0] = input;
    let (mut top, mut pc) = (0, 0);
    while pc < code.len() {
        let op = code[pc];
        pc += 1;
        match op {
            0x60 => {
                top += 1;
                stack[top] = U256::from(code[pc]);
                pc += 1;
            }
            0x80 => {
                stack[top + 1] = stack[top];
                top += 1;
            }
            1 | 2 | 0x18 => {
                let rhs = stack[top];
                top -= 1;
                if op == 1 {
                    stack[top] = stack[top].wrapping_add(rhs);
                } else if op == 2 {
                    stack[top] = stack[top].wrapping_mul(rhs);
                } else {
                    stack[top] ^= rhs;
                }
            }
            _ => panic!("bad opcode"),
        }
    }
    stack[top]
}
fn evm(seed: u64, rounds: usize) -> U256 {
    let mut code = Vec::new();
    for i in 0..128 {
        code.extend([0x80, 0x60, 34, 2, 0x60, i, 1, 0x18]);
    }
    let mut result = U256::from(seed);
    for _ in 0..rounds {
        result = execute(&code, result);
    }
    result
}
fn main() {
    let args: Vec<_> = std::env::args().collect();
    let seed = args[2].parse().unwrap();
    let rounds = args[3].parse().unwrap();
    let result = match args[1].as_str() {
        "invoices" => U256::from(invoices(seed, rounds)),
        "bitmap" => bitmap(seed, rounds),
        "vesting" => U256::from(vesting(seed, rounds)),
        "evm" => evm(seed, rounds),
        _ => panic!("unknown program"),
    };
    println!("{result}");
}
