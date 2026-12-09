#!/usr/bin/env bash
# Usage: tools/tls_suites/x509_diff.sh [kova]
# The x509 differential: every certificate of x509-limbo's limbo.json (C2SP/x509-limbo, pinned in
# fetch.sh) and of the system's bundle ($SSL_CERT_FILE, else the first of the usual paths that
# exists), parsed by Go's crypto/x509 (x509_go) and by std::x509 (x509_kova), each printing
# the fields std::x509 reads, or that it refused the certificate. A certificate whose lines
# differ is a difference; x509.expected lists each one there is, with its reason. Prints the
# differences not listed and the listed ones that went away; exits 1 if there is either.
# Needs go, curl (the first run only: limbo.json is fetched once, fetch.sh), sha256sum.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")

. "$here/fetch.sh"
fetch_limbo

bundle=${SSL_CERT_FILE:-}
if [ -z "$bundle" ]; then
  for f in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
    if [ -f "$f" ]; then
      bundle=$f
      break
    fi
  done
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
(cd "$here/x509_go" && go run . list "$limbo" "$bundle") >"$work/certs.txt"
(cd "$here/x509_go" && go run . fields "$work/certs.txt" "$bundle") >"$work/go.txt"
(cd "$work" && "$kova" build --out-dir=. --release "$here/x509_kova/x509_kova.kova" >/dev/null)
"$work/x509_kova" "$work/certs.txt" "$bundle" "$work/go.txt" >"$work/kova.txt"
if [ "$(wc -l <"$work/go.txt")" != "$(wc -l <"$work/kova.txt")" ]; then
  echo "x509_diff: x509_go and x509_kova printed different numbers of lines" >&2
  exit 1
fi

# One line per certificate whose lines differ, past the error messages: `NAME go=… | kova=…`,
# or `NAME fields: <the fields that differ>`.
paste -d'\n' "$work/go.txt" "$work/kova.txt" | awk '
NR % 2 == 1 { g = $0; next }
{
    a = $0
    gn = g; sub(/ error: .*/, " error", gn)
    an = a; sub(/ error: .*/, " error", an)
    if (gn == an) next
    split(g, x, " "); split(a, y, " ")
    gerr = x[2] == "error:"; aerr = y[2] == "error:"
    if (!gerr && !aerr) {
        n = split(g, x, " "); d = ""
        for (i = 2; i <= n; i++) if (x[i] != y[i]) { split(x[i], k, "="); d = d " " k[1] }
        print x[1] " fields:" d
    } else {
        ge = "ok"; if (gerr) { ge = g; sub(/^[^ ]* /, "", ge) }
        ae = "ok"; if (aerr) { ae = a; sub(/^[^ ]* /, "", ae) }
        print x[1] " go=" ge " | kova=" ae
    }
}' >"$work/differences.txt"

grep -v '^#' "$here/x509.expected" | awk 'NF { print $1 }' | sort >"$work/listed"
awk '{ print $1 }' "$work/differences.txt" | sort >"$work/found"
status=0
if ! comm -13 "$work/listed" "$work/found" | grep -q .; then :; else
  echo "differences not in x509.expected:"
  comm -13 "$work/listed" "$work/found" | grep -aFwf - "$work/differences.txt" | sed 's/^/  /'
  status=1
fi
if comm -23 "$work/listed" "$work/found" | grep -q .; then
  echo "in x509.expected, no longer a difference:"
  comm -23 "$work/listed" "$work/found" | sed 's/^/  /'
  status=1
fi
echo "x509_diff: $(grep -avc "^bundle" "$work/go.txt") certificates, $(($(wc -l <"$work/found"))) differences, $(tail -1 "$work/kova.txt")"
exit $status
