#!/usr/bin/env bash
# Usage: tools/tls_suites/openssl.sh [kova]
# std::tls's client against `openssl s_server`, on 127.0.0.1 only: each case starts one
# server (its certificate chain made here with `openssl`, valid from now), connects
# openssl_kova, a Kova program over std::tls, to it, and prints `CASE CLIENT | server:
# SERVER`, CLIENT what openssl_kova printed and SERVER the reason of the server's first SSL
# error, else `clean`, the suite the handshake agreed on and, from a `-rev` server, the
# group. The lines must be openssl.expected's; a difference is printed and fails the run.
# `mlkem` takes X25519MLKEM768 alone, the hybrid whose share the client sends first; the
# cases of one suite take X25519 alone, whose share it sends beside it.
# `p256-group` takes P-256 alone, so the server asks for its share by a HelloRetryRequest;
# `aes256-p256-group` too, under TLS_AES_256_GCM_SHA384, whose hash, SHA-384, the
# HelloRetryRequest's transcript takes. `aes-only` takes the AES-GCM suites alone, which a
# client on a machine without AES-GCM doesn't offer (there: `TlsNeedsAesGcm`).
# `lines` cases exchange two lines with a `-rev` server, which then sends close_notify;
# `close` sends this client's close_notify to a server that tells it from a truncation,
# which `drop` makes (its server sends no session ticket, which the client would leave unread:
# a socket closed with bytes unread is reset, and the server, on macOS at least, then reports
# no truncation). `rsa-pss384` and `rsa-pss512` sign the CertificateVerify with RSA-PSS
# of SHA-384 and SHA-512, the server's only scheme. `long` sends 16 MiB each way through a
# `-rev` server. `keyupdate` (run_keyupdate): the server sends a KeyUpdate asking for the
# client's, then a line; the client answers with its KeyUpdate before its next line, which
# the server reads under the client's next key: the server's `-msg` shows both KeyUpdates.
# `client-auth` asks for a client certificate, which this client answers with none;
# `client-cert-required` (and its `tls12-` twin) requires one: `TlsFailed`, at the first read
# in TLS 1.3 (certificate_required; never `Reset`, as the client's Certificate and Finished
# go in one write), in the handshake in TLS 1.2.
# `www-*` cases fetch `https://NAME:PORT/` through `http::Client` from an `-www` server,
# one per suite; `keep` (run_keep) sends five requests on one client to
# `https_server.py`, Python's `ssl` over OpenSSL, which keeps the connection and sends
# NewSessionTickets after the handshake.
# The `tls12-*` cases take TLS 1.2 alone (`-tls1_2`): one a suite of the six the client
# offers (`-cipher`), the P-256 chain (an intermediate in it) and the RSA one, each RSA
# scheme the server may sign its key exchange with (`-sigalgs`, PSS and PKCS#1 v1.5) and
# ECDSA with SHA-384 by a P-256 key, which TLS 1.2 allows; P-256's key exchange, a
# CertificateRequest answered empty, the master secret without the extended one
# (`-no_ems`), close and drop, 16 MiB each way, an http fetch; no shared suite (RSA key
# exchange alone) or group (P-384 alone); a P-384 leaf, which OpenSSL takes in TLS 1.2 only
# where the client's supported_groups lists P-384 (RFC 8422 5.1.1), as this one's doesn't, as
# it can't agree on a P-384 key; and `tls12-renegotiate` (run_renegotiate): the server asks to
# renegotiate (`R` through a FIFO, as `keyupdate`), which the client refuses with
# no_renegotiation. A TLS 1.3 case that names its suites alone (`-ciphersuites`) takes TLS
# 1.3 alone (`-tls1_3`), else the server would agree on TLS 1.2.
# Needs openssl (3.5 or a later 3.x: openssl.expected holds its answers, and an older one has
# no ML-KEM group nor `-no_ems`, words its alerts otherwise and fails to make the certificates;
# OpenSSL 4 words them otherwise too), python3 (a free port), a C compiler, and a CPU that runs
# AES-GCM (`crypto::aes_gcm_available()`): openssl.expected is such a machine's, whose client offers it.
# Bash 3.2 (macOS's) takes an empty array under `set -u` as unset: `${a[@]+"${a[@]}"}` expands it.
set -euo pipefail
version=$(openssl version)
minor=$(echo "$version" | sed -n 's/^OpenSSL 3\.\([0-9]*\)\..*/\1/p')
if [ -z "$minor" ] || [ "$minor" -lt 5 ]; then
  echo "openssl: needs OpenSSL 3.5 or a later 3.x, found $(command -v openssl): $version" >&2
  exit 1
fi
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")

work=$(mktemp -d)
pids=()
cleanup() {
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT
cd "$work"
"$kova" build --out-dir=. --release "$here/openssl_kova/openssl_kova.kova" >/dev/null

# ca NAME KEY…: a self-signed root, NAME.pem and NAME.key.
ca() {
  local name=$1
  shift
  openssl req -x509 -new "$@" -nodes -keyout "$name.key" -out "$name.pem" -subj "/CN=Kova Suite $name" \
    -days 2 -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null
}

# signed NAME ISSUER KIND EXTRA… -- KEY…: NAME.pem, signed by ISSUER, for the names
# `localhost` and 127.0.0.1, KIND `leaf` or `ca` (an intermediate); EXTRA goes to `openssl x509`.
signed() {
  local name=$1 issuer=$2 kind=$3
  shift 3
  local extra=()
  while [ "$1" != "--" ]; do extra+=("$1"); shift; done
  shift
  openssl req -new "$@" -nodes -keyout "$name.key" -out "$name.csr" -subj "/CN=Kova Suite $name" 2>/dev/null
  if [ "$kind" = ca ]; then
    printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n' >"$name.ext"
  else
    printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n' >"$name.ext"
  fi
  openssl x509 -req -in "$name.csr" -CA "$issuer.pem" -CAkey "$issuer.key" -set_serial "0x$(openssl rand -hex 8)" \
    -out "$name.pem" -extfile "$name.ext" ${extra[@]+"${extra[@]}"} 2>/dev/null
}

p256=(-newkey ec -pkeyopt ec_paramgen_curve:P-256)
p384=(-newkey ec -pkeyopt ec_paramgen_curve:P-384)
rsa=(-newkey rsa:2048)
ca root-p256 "${p256[@]}"
signed inter-p256 root-p256 ca -days 2 -- "${p256[@]}"
signed leaf-p256 inter-p256 leaf -days 2 -- "${p256[@]}"
signed expired-p256 inter-p256 leaf -not_before 20200101000000Z -not_after 20210101000000Z -- "${p256[@]}"
ca root-rsa "${rsa[@]}"
signed leaf-rsa root-rsa leaf -days 2 -- "${rsa[@]}"
ca root-p384 "${p384[@]}" -sha384
signed leaf-p384 root-p384 leaf -days 2 -sha384 -- "${p384[@]}"
ca root-other "${p256[@]}"

# run CASE MODE NAME ROOT LEAF SERVER_FLAG…: one server, one connection.
run() {
  local case=$1 mode=$2 name=$3 root=$4 leaf=$5
  shift 5
  local port chain=() rev=()
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  [ "$leaf" = leaf-p256 ] || [ "$leaf" = expired-p256 ] && chain=(-cert_chain inter-p256.pem)
  [ "$mode" = lines ] || [ "$mode" = long ] && rev=(-rev)
  [ "$mode" = fetch ] && rev=(-www)
  # The server's standard input stays open while it serves: its end would end the session.
  (sleep 20 | openssl s_server -accept "127.0.0.1:$port" -naccept 1 -cert "$leaf.pem" -key "$leaf.key" \
    ${chain[@]+"${chain[@]}"} ${rev[@]+"${rev[@]}"} "$@" >"$case.server" 2>&1) &
  pids+=($!)
  for _ in $(seq 100); do grep -q ACCEPT "$case.server" 2>/dev/null && break; sleep 0.05; done
  local client
  client=$(./openssl_kova "127.0.0.1:$port" "$name" "$root.pem" "$mode" 2>&1) || client="$client (status $?)"
  # `-www` prints its session statistics last, after the page went.
  for _ in $(seq 100); do grep -q "CONNECTION CLOSED\|ERROR\|^[0-9A-F]*:error:\|cache full overflows" "$case.server" && break; sleep 0.05; done
  sleep 0.1
  local server
  server=$(sed -n 's/^[0-9A-F]*:error:[0-9A-F]*:SSL routines:[^:]*:\([^:]*\):.*/\1/p' "$case.server" | head -1)
  if [ -z "$server" ]; then
    # `-rev` prints the suite as `Ciphersuite: …`, the other mode as `CIPHER is …`, `-www`
    # none (the page names it); `-rev` alone the group, as `Peer Temp Key: …`.
    local suite
    suite=$(sed -n 's/^Ciphersuite: //p; s/^CIPHER is //p' "$case.server" | head -1)
    server="clean${suite:+, $suite}"
    server="$server$(sed -n 's/^Peer Temp Key: \(ECDH, \)\{0,1\}\([^,]*\).*/, \2/p' "$case.server" | head -1)"
  fi
  echo "$case $client | server: $server"
}

# until FILE PATTERN: waits up to 5 s for a line of FILE to match PATTERN.
until_line() {
  for _ in $(seq 100); do grep -q "$2" "$1" 2>/dev/null && return; sleep 0.05; done
}

# run_keyupdate: the `keyupdate` case, a server whose standard input, a FIFO, sends it `K`,
# its command for a KeyUpdate that asks for the peer's, once the client's `hello` is in,
# then the line `ping`, a second later: the server reads `K` and `ping` in two reads (one read
# holding both is taken as the command alone), and its `SSL_do_handshake` line, which would show
# that it took `K`, stays in its output buffer until it exits, so there is nothing to wait for.
# The client has 10 s in all.
run_keyupdate() {
  local case=keyupdate port client client_pid
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  mkfifo "$case.in"
  openssl s_server -accept "127.0.0.1:$port" -naccept 1 -cert leaf-p256.pem -key leaf-p256.key \
    -cert_chain inter-p256.pem -msg <"$case.in" >"$case.server" 2>&1 &
  pids+=($!)
  exec 3>"$case.in"
  until_line "$case.server" ACCEPT
  ./openssl_kova "127.0.0.1:$port" localhost root-p256.pem keyupdate >"$case.client" 2>&1 &
  client_pid=$!
  until_line "$case.server" '^hello$'
  printf 'K\n' >&3
  sleep 1
  printf 'ping\n' >&3
  wait "$client_pid" || echo "(status $?)" >>"$case.client"
  until_line "$case.server" "^pong$"
  exec 3>&-
  client=$(cat "$case.client")
  # Each KeyUpdate's bytes, the line after its `-msg` line: sent (>>>), then received (<<<).
  local server sent received
  sent=$(grep -A1 '^>>> .*KeyUpdate' "$case.server" | sed -n 's/^ \{1,\}//p' | paste -sd, -)
  received=$(grep -A1 '^<<< .*KeyUpdate' "$case.server" | sed -n 's/^ \{1,\}//p' | paste -sd, -)
  server=$(sed -n 's/^[0-9A-F]*:error:[0-9A-F]*:SSL routines:[^:]*:\([^:]*\):.*/\1/p' "$case.server" | head -1)
  if [ -z "$server" ]; then
    server="clean, $(sed -n 's/^CIPHER is //p' "$case.server" | head -1)"
  fi
  echo "$case $client | server: $server, sent KeyUpdate $sent, received KeyUpdate $received," \
    "read $(grep -c '^pong$' "$case.server") pong"
}

# run_renegotiate: the `tls12-renegotiate` case, a TLS 1.2 server whose standard input, a
# FIFO, sends it `R`, its command for a HelloRequest, once the client's `hello` is in, then
# the line `ping`, which the client never reads: it ends the connection at the HelloRequest.
run_renegotiate() {
  local case=tls12-renegotiate port client client_pid
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  mkfifo "$case.in"
  openssl s_server -accept "127.0.0.1:$port" -naccept 1 -cert leaf-p256.pem -key leaf-p256.key \
    -cert_chain inter-p256.pem -tls1_2 <"$case.in" >"$case.server" 2>&1 &
  pids+=($!)
  exec 4>"$case.in"
  until_line "$case.server" ACCEPT
  ./openssl_kova "127.0.0.1:$port" localhost root-p256.pem keyupdate >"$case.client" 2>&1 &
  client_pid=$!
  until_line "$case.server" '^hello$'
  printf 'R\n' >&4
  wait "$client_pid" || echo "(status $?)" >>"$case.client"
  until_line "$case.server" 'ERROR\|error:'
  exec 4>&-
  client=$(cat "$case.client")
  local server
  server=$(sed -n 's/^[0-9A-F]*:error:[0-9A-F]*:SSL routines:[^:]*:\([^:]*\):.*/\1/p' "$case.server" | head -1)
  echo "$case $client | server: ${server:-clean}"
}

# run_keep: the `keep` case, against https_server.py with the P-256 chain.
run_keep() {
  local port client
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  cat leaf-p256.pem inter-p256.pem >chain-p256.pem
  python3 "$here/https_server.py" "$port" chain-p256.pem leaf-p256.key >keep.server 2>&1 &
  pids+=($!)
  until_line keep.server '^ready$'
  client=$(./openssl_kova "127.0.0.1:$port" localhost root-p256.pem keep 2>&1) || client="$client (status $?)"
  echo "keep $client | server: python $(python3 -c 'import ssl; print(ssl.OPENSSL_VERSION.split()[0])')"
}

{
  run p256 lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256 -groups X25519
  run p256-ip lines 127.0.0.1 root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256 -groups X25519
  run rsa lines localhost root-rsa leaf-rsa -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256 -groups X25519
  run p384 lines localhost root-p384 leaf-p384 -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256 -groups X25519
  run aes128 lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256 -groups X25519
  run aes256 lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384 -groups X25519
  run defaults lines localhost root-p256 leaf-p256
  run aes-only lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256
  run client-auth lines localhost root-p256 leaf-p256 -verify 1
  run client-cert-required lines localhost root-p256 leaf-p256 -tls1_3 -Verify 1
  run close close localhost root-p256 leaf-p256
  run drop drop localhost root-p256 leaf-p256 -num_tickets 0
  run wrong-name lines example.com root-p256 leaf-p256
  run expired lines localhost root-p256 expired-p256
  run untrusted lines localhost root-other leaf-p256
  run no-shared-suite lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_128_CCM_SHA256
  run mlkem lines localhost root-p256 leaf-p256 -groups X25519MLKEM768
  run p256-group lines localhost root-p256 leaf-p256 -groups P-256
  run aes256-p256-group lines localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384 -groups P-256
  run no-shared-group lines localhost root-p256 leaf-p256 -groups P-384
  run tls12-only lines localhost root-p256 leaf-p256 -tls1_2
  run rsa-pss384 lines localhost root-rsa leaf-rsa -sigalgs rsa_pss_rsae_sha384
  run rsa-pss512 lines localhost root-rsa leaf-rsa -sigalgs rsa_pss_rsae_sha512
  run long long localhost root-p256 leaf-p256
  run_keyupdate
  run www-chacha fetch localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256
  run www-aes128 fetch localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256
  run www-aes256 fetch localhost root-p256 leaf-p256 -tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384
  run www-ip fetch 127.0.0.1 root-p256 leaf-p256
  run www-rsa fetch localhost root-rsa leaf-rsa
  run www-p384 fetch localhost root-p384 leaf-p384
  run www-untrusted fetch localhost root-other leaf-p256
  run_keep
  run tls12-ecdsa-aes128 lines localhost root-p256 leaf-p256 -tls1_2 -cipher ECDHE-ECDSA-AES128-GCM-SHA256
  run tls12-ecdsa-aes256 lines localhost root-p256 leaf-p256 -tls1_2 -cipher ECDHE-ECDSA-AES256-GCM-SHA384
  run tls12-ecdsa-chacha lines localhost root-p256 leaf-p256 -tls1_2 -cipher ECDHE-ECDSA-CHACHA20-POLY1305
  run tls12-rsa-aes128 lines localhost root-rsa leaf-rsa -tls1_2 -cipher ECDHE-RSA-AES128-GCM-SHA256
  run tls12-rsa-aes256 lines localhost root-rsa leaf-rsa -tls1_2 -cipher ECDHE-RSA-AES256-GCM-SHA384
  run tls12-rsa-chacha lines localhost root-rsa leaf-rsa -tls1_2 -cipher ECDHE-RSA-CHACHA20-POLY1305
  run tls12-ip lines 127.0.0.1 root-p256 leaf-p256 -tls1_2
  run tls12-p384 lines localhost root-p384 leaf-p384 -tls1_2
  run tls12-p256-group lines localhost root-p256 leaf-p256 -tls1_2 -groups P-256
  run tls12-ecdsa-sha384 lines localhost root-p256 leaf-p256 -tls1_2 -sigalgs ecdsa_secp384r1_sha384
  run tls12-rsa-pss256 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pss_rsae_sha256
  run tls12-rsa-pss384 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pss_rsae_sha384
  run tls12-rsa-pss512 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pss_rsae_sha512
  run tls12-rsa-pkcs1-256 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pkcs1_sha256
  run tls12-rsa-pkcs1-384 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pkcs1_sha384
  run tls12-rsa-pkcs1-512 lines localhost root-rsa leaf-rsa -tls1_2 -sigalgs rsa_pkcs1_sha512
  run tls12-client-auth lines localhost root-p256 leaf-p256 -tls1_2 -verify 1
  run tls12-client-cert-required lines localhost root-p256 leaf-p256 -tls1_2 -Verify 1
  run tls12-no-ems lines localhost root-p256 leaf-p256 -tls1_2 -no_ems
  run tls12-close close localhost root-p256 leaf-p256 -tls1_2
  run tls12-drop drop localhost root-p256 leaf-p256 -tls1_2
  run tls12-long long localhost root-p256 leaf-p256 -tls1_2
  run tls12-untrusted lines localhost root-other leaf-p256 -tls1_2
  run tls12-no-shared-suite lines localhost root-rsa leaf-rsa -tls1_2 -cipher AES128-GCM-SHA256
  run tls12-no-shared-group lines localhost root-p256 leaf-p256 -tls1_2 -groups P-384
  run_renegotiate
  run www-tls12 fetch localhost root-p256 leaf-p256 -tls1_2
  run www-tls12-rsa fetch localhost root-rsa leaf-rsa -tls1_2
} >results.txt
if diff -u "$here/openssl.expected" results.txt; then
  echo "openssl: $(($(wc -l <results.txt))) cases as openssl.expected"
else
  echo "openssl: the outcome differs from openssl.expected (above: - expected, + this run)"
  exit 1
fi
