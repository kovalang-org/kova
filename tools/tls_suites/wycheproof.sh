#!/usr/bin/env bash
# Usage: tools/tls_suites/wycheproof.sh /absolute/path/to/kova [--update]
# Wycheproof (C2SP/wycheproof, pinned in fetch.sh, testvectors_v1) through std::crypto: each test of
# its files there, a line each (wycheproof.py lines), run by wycheproof_kova, a Kova program
# over std::crypto, and judged (wycheproof.py report): a valid case accepted with Wycheproof's
# output, an invalid one rejected, never a panic. The report, each file's counts and what
# std::crypto did with each `acceptable` case, and the tests of the groups it doesn't run,
# skipped with why (`aes_gcm_test`'s nonces of other than 96 bits, AES-192; signatures
# hashed with other than SHA-256, SHA-384 or SHA-512, PSS's MGF1 with another hash than the
# message's, or its salt of another length than the hash's), must be wycheproof.expected;
# `--update` rewrites that instead. Exits 1 on a difference or a failure.
# Needs python3, curl (the first run only: the files are fetched once, fetch.sh) and a C
# compiler.
set -euo pipefail
. "$(dirname "$0")/compiler.sh"
update=${1:-}

. "$here/fetch.sh"
fetch_wycheproof

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 "$here/wycheproof.py" lines "${files[@]}" >"$work/lines.txt"
(cd "$work" && kova build --out-dir=. --release "$here/wycheproof_kova/wycheproof_kova.kova" >/dev/null)
ran=0
"$work/wycheproof_kova" "$work/lines.txt" >"$work/outcomes.txt" || ran=$?
status=0
python3 "$here/wycheproof.py" report "$work/lines.txt" "$work/outcomes.txt" >"$work/report.txt" || status=1
if [ $ran -ne 0 ]; then
  echo "wycheproof: wycheproof_kova ended with status $ran, after $(($(wc -l <"$work/outcomes.txt"))) of $(($(wc -l <"$work/lines.txt"))) tests"
  status=1
fi
if [ "$update" = --update ]; then
  cp "$work/report.txt" "$here/wycheproof.expected"
elif ! diff -u "$here/wycheproof.expected" "$work/report.txt"; then
  status=1
fi
grep '^FAIL' "$work/report.txt" || true
echo "wycheproof: $(($(wc -l <"$work/lines.txt"))) tests in ${#files[@]} files, $(grep -c '^FAIL' "$work/report.txt" || true) failed, $(awk '/ skipped$/ { n += $(NF - 1) } END { print n + 0 }' "$work/report.txt") skipped, $(($(awk '/^# acceptable/ { on = 1; next } /^#/ { on = 0 } on' "$work/report.txt" | wc -l))) acceptable listed, $(grep -c "^[^#].*can't hold" "$work/report.txt" || true) rejected before a call"
exit $status
