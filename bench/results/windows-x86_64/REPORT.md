# Windows x86-64 vs Linux at c5b745969

Wall time, one run. Compiler: `streams` without caches. Programs: release, after one warm-up.

One reading on a laptop, not a prediction for native Windows: neither side was pinned (16 Linux CPUs, 4 Windows vCPUs). Computation was close (`spectralnorm` 1.08×). An empty program took 0.4 ms on Linux and 6 ms in the VM after warm-up, explaining most of the startup and short Lox gaps. `check` includes the first launch with Defender: even `--help` took 2.23 s, then 7 ms. Repeating `check`, `build` and `test` on Windows took 21, 31 and 663 ms; `test` writes a fresh executable and starts it once per test. The set gap shrank on repeat, and four Linux CPUs nearly matched the Windows map-reduce loop. Redirected output stands out: `print` and buffered `fasta` create Windows events on each write.

| Row | Linux ms | Windows ms | Windows / Linux |
| --- | --- | --- | --- |
| check | 13.849 | 2581.046 | 186.37× |
| build | 12.265 | 60.935 | 4.97× |
| test | 31.917 | 825.593 | 25.87× |
| sort-main | 482.164 | 547.410 | 1.14× |
| map-main | 316.067 | 577.571 | 1.83× |
| lru-main | 349.152 | 385.402 | 1.10× |
| trees-main | 612.236 | 728.936 | 1.19× |
| json-main | 205.002 | 312.972 | 1.53× |
| sieve-main | 910.489 | 990.045 | 1.09× |
| set-main | 226.960 | 492.975 | 2.17× |
| frontend | 383.457 | 627.676 | 1.64× |
| raytrace-main | 184.645 | 214.736 | 1.16× |
| nbody-main | 249.419 | 273.933 | 1.10× |
| spectralnorm-main | 394.055 | 424.941 | 1.08× |
| mandelbrot-main | 429.514 | 441.446 | 1.03× |
| regex_logs-main | 270.971 | 259.111 | 0.96× |
| byte_hash/order | 20.991 | 26.602 | 1.27× |
| byte_hash/shifts | 20.618 | 28.323 | 1.37× |
| num_text/prices | 416.873 | 465.629 | 1.12× |
| num_text/roundtrip | 54.011 | 68.335 | 1.27× |
| int_loops/sum | 137.189 | 148.495 | 1.08× |
| int_loops/dot | 161.769 | 167.993 | 1.04× |
| int_loops/histogram | 87.889 | 98.606 | 1.12× |
| int_loops/prefix | 109.907 | 117.147 | 1.07× |
| int_loops/adler | 139.563 | 151.161 | 1.08× |
| index_loops/edit | 162.597 | 171.750 | 1.06× |
| index_loops/life | 173.942 | 220.910 | 1.27× |
| index_loops/bfs | 201.978 | 254.939 | 1.26× |
| string_keys/count | 881.225 | 1037.002 | 1.18× |
| string_keys/sort | 255.373 | 280.366 | 1.10× |
| output_volume/lines | 381.592 | 524.292 | 1.37× |
| output_volume/fasta | 31.245 | 126.741 | 4.06× |
| output_volume/print | 360.489 | 1874.128 | 5.20× |
| ownership_churn/nested | 103.912 | 146.410 | 1.41× |
| ownership_churn/records | 123.977 | 140.002 | 1.13× |
| concurrency/pingpong | 6561.879 | 544.714 | 0.08× |
| concurrency/spawn | 855.820 | 409.949 | 0.48× |
| concurrency/mapreduce | 13.039 | 31.862 | 2.44× |
| concurrency/lock | 60.130 | 76.371 | 1.27× |
| wide_ints/pidigits | 94.336 | 99.662 | 1.06× |
| wide_ints/mulhash | 140.845 | 154.858 | 1.10× |
| unicode_text/fold | 304.113 | 328.712 | 1.08× |
| unicode_text/graphemes | 260.245 | 297.352 | 1.14× |
| unicode_text/width | 236.647 | 272.717 | 1.15× |
| math_fns/blackscholes | 304.584 | 283.946 | 0.93× |
| math_fns/softmax | 191.916 | 187.803 | 0.98× |
| math_fns/trig | 410.924 | 429.673 | 1.05× |
| startup/hello | 0.407 | 6.020 | 14.80× |
| startup/cli | 0.655 | 5.769 | 8.81× |
| lox/binary_trees/smoke | 6.721 | 11.925 | 1.77× |
| lox/equality/smoke | 9.570 | 13.983 | 1.46× |
| lox/fib/smoke | 7.861 | 15.765 | 2.01× |
| lox/instantiation/smoke | 9.274 | 15.034 | 1.62× |
| lox/invocation/smoke | 8.788 | 14.752 | 1.68× |
| lox/method_call/smoke | 15.961 | 21.663 | 1.36× |
| lox/properties/smoke | 9.977 | 16.461 | 1.65× |
| lox/string_equality/smoke | 122.040 | 131.222 | 1.08× |
| lox/trees/smoke | 12.984 | 22.275 | 1.72× |
| lox/zoo/smoke | 5.460 | 12.382 | 2.27× |
| lox/zoo_batch/smoke | 102.016 | 108.467 | 1.06× |
| loc/5000 | 250.575 | 446.423 | 1.78× |
| text_walks/lines | 111.574 | 145.166 | 1.30× |
| text_walks/split | 217.051 | 261.807 | 1.21× |
| text_walks/words | 193.766 | 242.257 | 1.25× |
