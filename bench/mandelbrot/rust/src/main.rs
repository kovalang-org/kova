use std::io::{self, BufWriter, Write};

const SIZE: usize = 3001;
const MAX_ITERATIONS: usize = 50;

fn in_set(real: f64, imag: f64) -> bool {
    let (mut zr, mut zi) = (0.0, 0.0);
    let (mut zr_squared, mut zi_squared) = (0.0, 0.0);
    for _ in 0..MAX_ITERATIONS {
        zi = 2.0 * zr * zi + imag;
        zr = zr_squared - zi_squared + real;
        zr_squared = zr * zr;
        zi_squared = zi * zi;
        if zr_squared + zi_squared > 4.0 {
            return false;
        }
    }
    true
}

fn write_pbm(mut out: impl Write) -> io::Result<()> {
    write!(out, "P4\n{SIZE} {SIZE}\n")?;
    for y in 0..SIZE {
        let mut row = [0u8; SIZE.div_ceil(8)];
        let imag = 2.0 * y as f64 / SIZE as f64 - 1.0;
        for x in 0..SIZE {
            let real = 2.0 * x as f64 / SIZE as f64 - 1.5;
            if in_set(real, imag) {
                row[x / 8] |= 0x80 >> (x % 8);
            }
        }
        out.write_all(&row)?;
    }
    Ok(())
}

fn main() -> io::Result<()> {
    let mut out = BufWriter::new(io::stdout().lock());
    write_pbm(&mut out)?;
    out.flush()
}
