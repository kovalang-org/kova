# kstash

`source/` holds the unmodified library sources, manifest, build wrapper and [Apache-2.0 licence](source/LICENSE) from [kovalang-org/kstash at `9c31c64cb6d8d5571de8af2a4577872afb6a5bae`](https://github.com/kovalang-org/kstash/tree/9c31c64cb6d8d5571de8af2a4577872afb6a5bae). To refresh, replace `source/` with this subset of the new commit:

```sh
git -C "$KSTASH_CHECKOUT" archive "$COMMIT" LICENSE c.h kova.toml tools/kova src ':(exclude)*.test.kova' | tar -xC vendor/kstash/source
```

Each platform directory holds the matching `libkstash.a` and `kstash.h`. Linux archives target glibc, not musl. These are inputs to the compiler's link, not to programs it builds. This keeps `zig build` independent of an installed Kova. See [body store](../../src/design/build.md#machine-caches) for the opt-in settings.

## Rebuild

Run `python3 tools/rebuild_kstash.py` at the repository root on each native platform, with Zig 0.17.1, a system C compiler and a checkout containing kstash's pinned Kova commit `ce9c5c617971f6a72c80fd142c332c80df244f37`. The script uses `tools/kova_at.py` to build or reuse that compiler, links `.kova` to its install in a disposable copy of `source/` and runs `tools/kova build --release`.

Kova joins the library, including the Kova runtime, into a single object with the system linker. The script repacks it with `zig ar` to remove timestamps and user and group IDs. Rebuild twice and compare the SHA-256 sums below; changing the C compiler, linker or SDK can change the object bytes. The Linux x86-64 archive uses GCC 15.3.1 and GNU ld 2.45.1; the Linux arm64 archive uses Ubuntu 24.04's GCC 13.3.0. The macOS arm64 archive uses Apple clang 17.0.0 (clang-1700.0.13.5) on macOS 15.

```text
a638f77db82aa87730e9c4c8236ce30b46438e392637fa423dd52b89cb86e829  linux-x86_64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-x86_64/kstash.h
8b1559f4df13c5febe06299f34ee7d0055d74df9cefeb6b6233d3045f086c006  linux-arm64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-arm64/kstash.h
673bb9106fc79c48241e835e9f94e7fe6b7f765215634f50a747a7e10a3760e3  macos-arm64/libkstash.a
a9310ed7313c62f614e9333fb7e80982ba75672bc451a232d6bfdd1951d95898  macos-arm64/kstash.h
```
