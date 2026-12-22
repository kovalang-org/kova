# kstash

The compiler imports [kstash v0.1.1](https://github.com/kovalang-org/kstash/tree/v0.1.1) as a [Git dependency](../../compiler/kova.toml). Kova fetches the tagged package, checks its BLAKE3 hash and compiles it with the compiler's runtime. The dependency cache excludes the [licence](LICENSE), so this directory keeps it for distribution.

For an offline build, [provision the dependency](../../tools/gate/README.md#compiler-git-dependency) before disconnecting. To update it, use `kova add` in `compiler/` and update the bootstrap pins in [seed.py](../../tools/bootstrap/seed.py) from the verified cache entry: the manifest line, entry name and SHA-256 over each sorted relative path, a zero byte and the raw SHA-256 of its contents. Check the licence at the new tag too.
