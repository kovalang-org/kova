#!/usr/bin/env bash
# Usage: tools/tls_suites/live.sh [kova]
# std::http's client against sites on the internet (opt-in: `zig build tls-suites
# -Dsuite=live`, never in the suites' default run; the network, so its outcome is the
# internet's). live_kova GETs each site's URL through one http::Client with the system's
# roots and reads the body whole; a line a site: what it answered (status and body bytes, or
# the client's error) and, for the record, what `openssl s_client` sees there: the
# protocol, the suite, and each certificate of the chain sent, its key and its issuer's
# signature. The sites: chains of RSA, of P-256 and of P-384 keys, servers that take
# AES-GCM alone, and servers of TLS 1.2 alone, of each suite kind: ECDSA and RSA,
# AES-128-GCM, AES-256-GCM and ChaCha20-Poly1305. A site may name its port (`HOST:PORT`). A
# status of any kind passes, a 403 too (the client sends no user-agent); an error fails the
# run.
# Needs openssl, a C compiler, the network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")

sites=(
  www.google.com        # P-256 leaf; Google Trust Services
  github.com            # P-256 leaf; Sectigo
  letsencrypt.org       # P-256 leaf under P-384 intermediates (Let's Encrypt)
  www.cloudflare.com
  www.wikipedia.org
  www.amazon.com        # RSA
  www.microsoft.com     # RSA
  www.apple.com
  example.com
  go.dev
  pypi.org
  www.bing.com
  login.microsoftonline.com  # AES-GCM only
  sts.amazonaws.com          # AES-GCM only
  api.nuget.org              # AES-GCM only
  tls-v1-2.badssl.com:1012   # TLS 1.2 only: ECDHE-RSA, AES-256-GCM
  ecc256.badssl.com          # TLS 1.2 only: ECDHE-ECDSA, AES-128-GCM
  rsa2048.badssl.com         # TLS 1.2 only: ECDHE-RSA, AES-128-GCM
  registry.npmjs.org         # TLS 1.2 only: ECDHE-ECDSA, ChaCha20-Poly1305
  www.baidu.com              # TLS 1.2 only: ECDHE-RSA
)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"$kova" build --out-dir=. --release "$here/live_kova/live_kova.kova" >/dev/null
urls=()
for s in "${sites[@]}"; do urls+=("https://$s/"); done
./live_kova "${urls[@]}" >kova.txt

failed=0
printf '%-27s | %-24s | %s\n' site "Kova's client" "openssl s_client: protocol, suite; chain: key / signature"
for s in "${sites[@]}"; do
  got=$(sed -n "s|^https://$s/ ||p" kova.txt)
  case $got in error*) failed=1 ;; esac
  address=$s
  [[ $s == *:* ]] || address=$s:443
  seen=$(timeout 15 openssl s_client -connect "$address" -servername "${s%%:*}" -showcerts </dev/null 2>/dev/null || true)
  protocol=$(sed -n 's/^New, \(TLSv[0-9.]*\), Cipher is \(.*\)/\1, \2/p' <<<"$seen" | head -1)
  chain=$(sed -n 's/^ *a:PKEY: \([^;]*\); sigalg: \(.*\)/\1 \/ \2/p' <<<"$seen" | paste -sd ';' | sed 's/;/; /g')
  printf '%-27s | %-24s | %s; %s\n' "$s" "$got" "${protocol:-?}" "${chain:-?}"
done
if [ $failed = 1 ]; then
  echo "live: a site failed (above)"
  exit 1
fi
echo "live: ${#sites[@]} sites answered"
