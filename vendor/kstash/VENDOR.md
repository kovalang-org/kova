# kstash

The Kova compiler imports [kstash](https://github.com/kovalang-org/kstash) as a [path dependency](../../compiler/kova.toml). [compiler/vendor/kstash](../../compiler/vendor/kstash/) contains the unmodified library sources, manifest, C support header and [Apache-2.0 licence](../../compiler/vendor/kstash/LICENSE) from [7019c32](https://github.com/kovalang-org/kstash/tree/7019c32c7de32b8b8c9ba74b8819ff9bdff48de7). The package lives inside `compiler/` so isolated builds include it, but outside `compiler/src/` so its modules belong only to kstash. It shares the compiler's runtime. The store format is unchanged.

To refresh, replace the directory with this subset of the new commit:

```sh
git -C "$KSTASH_CHECKOUT" archive "$COMMIT" LICENSE c.h kova.toml src ':(exclude)*.test.kova' | tar -xC compiler/vendor/kstash
```

## Frozen archives

The Zig reference compiler still links the platform `libkstash.a` and uses its matching `kstash.h` from this directory. These archives were built from [9c31c64](https://github.com/kovalang-org/kstash/tree/9c31c64cb6d8d5571de8af2a4577872afb6a5bae) with Kova `d8ed5a3eaef823c87ad1f41a402bd7bfed1710b9`. Linux archives target glibc, not musl. Do not refresh these files with the Kova dependency.

```text
f2a22a4869700f413415a763cc09fbf132a62ccbf53968a9b95e02307b0912b4  linux-x86_64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-x86_64/kstash.h
9559122a507ed8196fcd9907c95e6300b94c67803e3bc1456c3f03c80ef3df64  linux-arm64/libkstash.a
be78ea48c1ac41e91153daf5940c5ff116cd8977832f11c2e75769b52bf09a59  linux-arm64/kstash.h
672fecbf71790ab54f50f246a9cea4167b13c84f8b3d78ebe48cdc5338143e91  macos-arm64/libkstash.a
a9310ed7313c62f614e9333fb7e80982ba75672bc451a232d6bfdd1951d95898  macos-arm64/kstash.h
```
