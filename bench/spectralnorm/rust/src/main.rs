const SIZE: usize = 3200;

fn matrix_entry(row: usize, col: usize) -> f64 {
    let diagonal = row + col;
    1.0 / (diagonal * (diagonal + 1) / 2 + row + 1) as f64
}

fn multiply(input: &[f64], output: &mut [f64]) {
    for (row, slot) in output.iter_mut().enumerate() {
        *slot = input
            .iter()
            .enumerate()
            .map(|(col, value)| matrix_entry(row, col) * value)
            .sum();
    }
}

fn multiply_transpose(input: &[f64], output: &mut [f64]) {
    for (row, slot) in output.iter_mut().enumerate() {
        *slot = input
            .iter()
            .enumerate()
            .map(|(col, value)| matrix_entry(col, row) * value)
            .sum();
    }
}

fn multiply_ata(input: &[f64], output: &mut [f64], intermediate: &mut [f64]) {
    multiply(input, intermediate);
    multiply_transpose(intermediate, output);
}

fn spectral_norm() -> (f64, f64) {
    let mut u = [1.0; SIZE];
    let mut v = [0.0; SIZE];
    let mut intermediate = [0.0; SIZE];
    for _ in 0..10 {
        multiply_ata(&u, &mut v, &mut intermediate);
        multiply_ata(&v, &mut u, &mut intermediate);
    }
    let (mut uv, mut vv) = (0.0, 0.0);
    for (u, v) in u.iter().zip(v.iter()) {
        uv += u * v;
        vv += v * v;
    }
    ((uv / vv).sqrt(), u[0])
}

fn main() {
    let (norm, first_component) = spectral_norm();
    println!("{norm:.9}\n{first_component:.9}");
}
