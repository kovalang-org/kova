#!/usr/bin/env bash
# Usage: tools/tls_suites/limbo.sh [kova]
# x509-limbo (C2SP/x509-limbo, pinned in fetch.sh) through x509::verify: each case of
# limbo.json, a line each (limbo.py lines), verified by limbo_kova, a Kova program over
# std::x509, passes where its outcome is limbo's expected result. Beside it, the
# differential: the same cases through limbo's own Go harness (harness/gocryptox509, Go's
# crypto/x509, built here) and through `openssl verify -x509_strict -purpose sslserver`
# with the case's name and time. limbo.expected lists each case that doesn't pass, a case
# not run among them, and each where x509::verify disagrees with both Go and OpenSSL
# (`differs ID`), each with why. Prints what isn't listed and what is listed and no longer
# so; exits 1 on either.
# Needs python3, go, openssl, curl (the first run only: limbo.json and the harness's files
# are fetched once, fetch.sh; Go's modules once into its module cache), sha256sum, a C
# compiler.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")

. "$here/fetch.sh"
fetch_limbo
harness=$suites/limbo-${limbo_rev:0:8}-gocryptox509
while read -r sum name; do
  fetch "https://raw.githubusercontent.com/C2SP/x509-limbo/$limbo_rev/harness/gocryptox509/$name" "$sum" "$harness/$name"
done <<'EOF'
2f1cc1576de1efb34ac9ddfb547e0e17bf42a0efe3eb91ee3a4409375caa5c5b main.go
6a379fdb0cbcd8c1f22ffa9707fa295ff397f539fc167e8f4ead5524db0719d6 schema.go
14210bf09977363ac83a97bd7e5bdab61c653e3224002fe2880310505fc8ddc5 go.mod
a3bc34a9696901be015ad796fdc97220b6f561ca76912c1606e367918e6c8493 go.sum
EOF

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 "$here/limbo.py" lines "$limbo" >"$work/lines.txt"
(cd "$work" && "$kova" build --out-dir=. --release "$here/limbo_kova/limbo_kova.kova" >/dev/null)
ran=0
"$work/limbo_kova" "$work/lines.txt" >"$work/kova.txt" || ran=$?
if [ $ran -ne 0 ]; then
  echo "limbo: limbo_kova ended with status $ran, after $(($(wc -l <"$work/kova.txt"))) cases"
  exit 1
fi
(cd "$harness" && go build -o "$work/gocryptox509" .)
"$work/gocryptox509" <"$limbo" >"$work/go.json" 2>/dev/null
python3 "$here/limbo.py" openssl "$limbo" "$work" >"$work/openssl.txt"
python3 "$here/limbo.py" report "$work/lines.txt" "$work/kova.txt" "$work/go.json" "$work/openssl.txt" "$here/limbo.expected"
