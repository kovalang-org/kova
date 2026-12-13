# kstash

`source/` holds the unmodified library sources, manifest, build wrapper and [Apache-2.0 licence](source/LICENSE) from [kovalang-org/kstash at `26183b06db36a31ebd39cd8542c2f2e37aa4fcf5`](https://github.com/kovalang-org/kstash/tree/26183b06db36a31ebd39cd8542c2f2e37aa4fcf5). To refresh, replace `source/` with this subset of the new commit:

```sh
git -C "$KSTASH_CHECKOUT" archive "$COMMIT" LICENSE c.h kova.toml tools/kova src ':(exclude)*.test.kova' | tar -xC vendor/kstash/source
```

Each platform directory holds the matching `libkstash.a` and `kstash.h`. Linux archives target glibc, not musl. These are inputs to the compiler's link, not to programs it builds. This keeps `zig build` independent of an installed Kova. See [body store](../../src/design/build.md#machine-caches) for the opt-in settings.

## Rebuild

Run `python3 tools/rebuild_kstash.py` at the repository root on each native platform, with Zig 0.17.1, a system C compiler and a checkout containing Kova commit `ce9c5c617971f6a72c80fd142c332c80df244f37`. The script uses `tools/kova_at.py` to build or reuse that compiler, links `.kova` to its install in a disposable copy of `source/` and runs `tools/kova build --release`. This pin, rather than `e3cc604db` in kstash's build instructions, gives local functions names in release ELF objects.

Kova joins the library, including the Kova runtime, into a single object with the system linker. The script repacks it with `zig ar` to remove timestamps and user and group IDs. Rebuild twice and compare the SHA-256 sums below; changing the C compiler, linker or SDK can change the object bytes. The Linux x86-64 archive uses GCC 15.3.1 and GNU ld 2.45.1; the Linux arm64 archive uses Ubuntu 24.04's GCC 13.3.0. The macOS arm64 archive uses Apple clang 17.0.0 (clang-1700.0.13.5) on macOS 15.

```text
f8a613d5b07f7ece7aa4f241ef84bdb6b49c8aa18900eb01cfc4a647a5d5518f  linux-x86_64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-x86_64/kstash.h
ed13eb54bce88d349eb61e39777f2694efa8d2845cb8b2170eac2fc0b33fc520  linux-arm64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-arm64/kstash.h
c402327a46cc93d6393b5e0f7fae738adadfb4fc63d89daf89c0269b5885e871  macos-arm64/libkstash.a
a9310ed7313c62f614e9333fb7e80982ba75672bc451a232d6bfdd1951d95898  macos-arm64/kstash.h
```
