#!/bin/sh
set -eu
sed 's/__ZSV_EXTRAS__DEFINE__//' out/zsv-1.4.4/include/zsv.h.in > out/zsv-1.4.4/include/zsv.h
clang --no-default-config -march=x86-64 -std=gnu11 -O2 -ffp-contract=off -Iout/zsv-1.4.4/include \
    c/main.c out/zsv-1.4.4/src/zsv.c out/zsv-1.4.4/app/utils/writer.c -o out/zsv-bench
for mode in Safe Fast; do
    zig build-exe -ORelease"$mode" -mcpu=baseline --dep csvzero -Mroot=zig/main.zig \
        -ORelease"$mode" -mcpu=baseline -Mcsvzero=out/csv-zero-0.5.0/src/root.zig -femit-bin=out/zig"$mode"
done
GOTOOLCHAIN=go1.27.5 GOEXPERIMENT= GOAMD64=v1 go build -trimpath -o out/go go/main.go
RUSTFLAGS=-Ctarget-cpu=x86-64 cargo build --release --locked --manifest-path rust/Cargo.toml
zig cc -target x86_64-linux-musl -O2 measure.c -o out/measure
./sep.sh dotnet build sep -c Release -p:RestoreLockedMode=true --artifacts-path /csv/out/dotnet
"${KOVA:-kova}" build --release --out-dir=out kova
