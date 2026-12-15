# Spectral norm

The C, C++, Go, Rust, Zig and Kova lanes are idiomatic ports of the algorithm in [Benchmarks Game C gcc #1](https://benchmarksgame-team.pages.debian.net/benchmarksgame/program/spectralnorm-gcc-1.html), contributed by Sebastien Loisel. See [LICENSE](LICENSE).

Each lane applies ten steps of power iteration to an implicit 3,200×3,200 matrix. The matrix entries are computed on demand, with two vectors alternating as input and output and one reusable intermediate vector. The first output line is the Benchmarks Game norm; the second is the first component of the final unnormalized iterate. Both use nine decimal places. The norm alone rounds to the same value after nine steps, but the iterate still changes.
