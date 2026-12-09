# ape, the Go original

The source of [ape](https://github.com/AaronCQL/ape) (MIT, by Aaron; [LICENSE](LICENSE)) at commit `90eee74c15047f09641e8742e454c2271b7e5908`: a command-line task board kept as Markdown files in a git repository, which runs git for every write. It is the Go lane of a build-cost comparison on a real program, beside its ports to [Rust](../rust/README.md) and [Kova](../kova/README.md), which were written from it for this comparison.

The files are the commit's, byte for byte, taken with `git archive`. Left out are the files that are neither program nor tests: the original's README, its specification (`SPEC.md`, which comments cite), its agent instructions, its install script and its release workflow. This README is ours. The repository's own checks don't build it; the [build-cost comparison](../../build_compare/README.md) builds and tests copies of it.

It uses Go's standard library only: one module, no dependencies.

## Build and test

```
go build
go test ./internal/...
APE_BIN=<absolute path to a build of ape> go test -count=1 ./e2e/
```

`go build` writes `./ape`. The unit tests are those under `internal/` (the `main` and `framework` packages have none). `e2e/` is the original's end-to-end suite: it runs a binary in temporary git repositories, builds one from this directory when `APE_BIN` is unset, and is the reference both ports pass unmodified.

## Size

Lines that are neither blank nor comments, program and tests counted apart; the end-to-end suite is in neither: 2,910 lines of program in 25 files and 3,700 of tests in 15 files, with 101 unit tests. Counted with `grep -hvE '^\s*(//|$)' FILES | wc -l`: program = the `*.go` files outside `e2e/` that aren't `*_test.go`; tests = the `*_test.go` files outside `e2e/`.
