# N-body

The C, C++, Go, Rust, Zig and Kova lanes are idiomatic ports of the algorithm in [Benchmarks Game C gcc #1](https://benchmarksgame-team.pages.debian.net/benchmarksgame/program/nbody-gcc-1.html), contributed by Christoph Bauer. See [LICENSE](LICENSE).

Each lane stores the Sun and four giant planets in an array of body structs, offsets the Sun's momentum and advances the system by 5,000,000 steps of 0.01. A small three-component value gives positions and velocities names without changing the array-of-structs layout. Output is the total energy before and after, each to nine decimal places.
