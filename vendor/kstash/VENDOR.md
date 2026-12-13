# kstash

`source/` holds the unmodified library sources, manifest, build wrapper and [Apache-2.0 licence](source/LICENSE) from [kovalang-org/kstash at `9c31c64cb6d8d5571de8af2a4577872afb6a5bae`](https://github.com/kovalang-org/kstash/tree/9c31c64cb6d8d5571de8af2a4577872afb6a5bae). To refresh, replace `source/` with this subset of the new commit:

```sh
git -C "$KSTASH_CHECKOUT" archive "$COMMIT" LICENSE c.h kova.toml tools/kova src ':(exclude)*.test.kova' | tar -xC vendor/kstash/source
```

Each platform directory holds the matching `libkstash.a` and `kstash.h`. Linux archives target glibc, not musl. These are inputs to the compiler's link, not to programs it builds. This keeps `zig build` independent of an installed Kova. See [body store](../../src/design/build.md#machine-caches) for the opt-in settings.

## Rebuild

Run `python3 tools/rebuild_kstash.py` at the repository root on each native platform, with Zig 0.17.1, a system C compiler and a checkout containing kstash's pinned Kova commit `d8ed5a3eaef823c87ad1f41a402bd7bfed1710b9`. The script uses `tools/kova_at.py` to build or reuse that compiler, links `.kova` to its install in a disposable copy of `source/` and runs `tools/kova build --release`.

Kova joins the library, including the Kova runtime, into a single object with the system linker. The script repacks it with `zig ar` to remove timestamps and user and group IDs. Rebuild twice and compare the SHA-256 sums below; changing the C compiler, linker or SDK can change the object bytes. The Linux x86-64 archive uses GCC 15.3.1 and GNU ld 2.45.1; the Linux arm64 archive uses Ubuntu 24.04's GCC 13.3.0. The macOS arm64 archive uses Apple clang 21.0.0 (clang-2100.4.1.1) on macOS 27.2; its object still targets macOS 15.0 (`minos` in `LC_BUILD_VERSION`).

```text
f2a22a4869700f413415a763cc09fbf132a62ccbf53968a9b95e02307b0912b4  linux-x86_64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-x86_64/kstash.h
9559122a507ed8196fcd9907c95e6300b94c67803e3bc1456c3f03c80ef3df64  linux-arm64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-arm64/kstash.h
672fecbf71790ab54f50f246a9cea4167b13c84f8b3d78ebe48cdc5338143e91  macos-arm64/libkstash.a
a9310ed7313c62f614e9333fb7e80982ba75672bc451a232d6bfdd1951d95898  macos-arm64/kstash.h
```
