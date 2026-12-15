# Mandelbrot

The C, C++, Go, Rust, Zig and Kova lanes are idiomatic ports of the algorithm in [Benchmarks Game C gcc #2](https://benchmarksgame-team.pages.debian.net/benchmarksgame/program/mandelbrot-gcc-2.html), contributed by Greg Buchholz. See [LICENSE](LICENSE).

Each lane tests a 3,001×3,001 grid with up to 50 iterations per pixel, testing the escape radius after each update, and writes a binary PBM image to stdout. One packed row at a time goes to buffered stdout, with zero padding at the end of each row. The scoreboard checks the SHA-256 of the entire stream, including the header and padding.
