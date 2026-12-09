#!/usr/bin/env bash
# Usage: tools/tls_suites/bogo.sh [kova] [--update]
# BoGo, BoringSSL's TLS test runner (ssl/test/runner, pinned in fetch.sh), against
# bogo_shim, a Kova program over std::tls, on localhost only: the runner starts the shim
# once a test, with the test's flags, as it starts BoringSSL's own; the shim exits 89 on a
# flag it can't honour (`-server` among them: the runner's "unimplemented", a skip), and
# bogo_config.json's DisabledTests names each test left out with why, its ErrorMap the
# shim's error for each of BoringSSL's. bogo.py then counts, from the runner's list of its
# tests (bogo_list.go.in) and what it ran: the tests by side, protocol and version, the
# passed, the disabled by reason, the 89s by flag, and lists the passed and the failed;
# that must be bogo.expected, else the difference is printed and the run fails; `--update`
# rewrites bogo.expected instead.
# Needs go (1.26), python3, curl and the network once (the runner's tree, fetch.sh, and
# its Go modules, into Go's module cache), sha256sum, tar, a C compiler, and a CPU that runs
# AES-GCM (`crypto::aes_gcm_available()`): bogo.expected is such a machine's, whose client
# offers it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")
update=${2:-}

. "$here/fetch.sh"
fetch_bogo
runner=$bogo/ssl/test/runner

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"$kova" build --out-dir=. --release "$here/bogo_shim/bogo_shim.kova" >/dev/null

# The runner's `init*()` and `add*Tests()` calls, in its `main`'s order, into the listing
# test, which an overlay adds to the runner's package for this build alone.
calls=$(awk '/^func main\(\)/ { m = 1 } m && /^\t(init[A-Za-z]*|add[A-Za-z0-9]*Tests)\(\)$/ { print } m && /^}/ { exit }' \
  "$runner/runner.go" | tr -d '\t' | paste -sd ';' -)
sed "s/ADD_TESTS/$calls/" "$here/bogo_list.go.in" >list_test.go
printf '{"Replace": {"%s": "%s"}}\n' "$runner/kova_list_test.go" "$work/list_test.go" >overlay.json
(cd "$bogo" && GOTOOLCHAIN=local go test -c -overlay "$work/overlay.json" -o "$work/runner.test" ./ssl/test/runner)

./runner.test -test.run '^TestKovaList$' -shim-config "$here/bogo_config.json" -kova-config config.json >list.txt
# The runner's exit status says nothing bogo.py doesn't: its output is read whole.
BOGO_SHIM_UNIMPLEMENTED=$work/unimplemented.txt ./runner.test -test.run '^TestAll$' \
  -shim-path "$work/bogo_shim" -shim-config config.json -allow-unimplemented -pipe \
  >run.txt 2>&1 || true
python3 "$here/bogo.py" list.txt run.txt unimplemented.txt >results.txt
if [ "$update" = --update ]; then
  cp results.txt "$here/bogo.expected"
  echo "bogo: bogo.expected rewritten: $(head -1 results.txt)"
elif diff -u "$here/bogo.expected" results.txt; then
  echo "bogo: $(head -1 results.txt), as bogo.expected"
else
  echo "bogo: the outcome differs from bogo.expected (above: - expected, + this run); the runner on each failed:"
  head -300 failures.txt
  exit 1
fi
