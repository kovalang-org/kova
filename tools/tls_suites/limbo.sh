#!/usr/bin/env bash
# Usage: tools/tls_suites/limbo.sh /absolute/path/to/kova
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
# are fetched once, fetch.sh; Go's modules once into its module cache), a C
# compiler.
set -euo pipefail
. "$(dirname "$0")/compiler.sh"

. "$here/fetch.sh"
fetch_limbo
fetch_harness

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 "$here/limbo.py" lines "$limbo" >"$work/lines.txt"
(cd "$work" && kova build --out-dir=. --release "$here/limbo_kova/limbo_kova.kova" >/dev/null)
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
