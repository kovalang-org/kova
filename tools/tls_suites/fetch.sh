# What the suites download, never vendored: every pin, and the functions that leave each input,
# checked against its pin (../pinned.py), in $XDG_CACHE_HOME/kova/suites/, fetched once. The
# suites' scripts source this. Run by itself (`bash fetch.sh`), it fetches all of it, and the Go
# modules the suites build into Go's module cache, so that the suites then need no network: a
# hosted job does so before its suites, and keeps both folders for later runs under this file's
# hash, so a pin belongs here and nowhere else.
# `fetch_limbo` sets $limbo to x509-limbo's limbo.json at $limbo_rev (C2SP/x509-limbo,
# Apache-2.0), `fetch_harness` $harness to its Go harness; `fetch_wycheproof` sets the array
# `files` to Wycheproof's test vectors at $wycheproof_rev (C2SP/wycheproof, Apache-2.0);
# `fetch_bogo` sets $bogo to the part of BoringSSL at $bogo_rev that BoGo, its TLS test runner,
# needs (google/boringssl, Apache-2.0). Needs python3 and tar, and curl the first time.
suites=${XDG_CACHE_HOME:-$HOME/.cache}/kova/suites
pinned=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/pinned.py
limbo_rev=b12423782a88abead01141fa6582254e3eb49e74
wycheproof_rev=65ca494727a52944c204441c860b039e6786b99b
# The last commit whose go.mod a Go 1.26 builds (the next asks for 1.27).
bogo_rev=784fcafc464b219638e1e7dcad923d7476093ab0
bogo_sum=2c5c15d661a782095676744b033ab733628e3f1fe4b9fcac09d1912248c796a1

# The files of stdin's lines, `SHA256 URL PATH`.
fetch() {
  if ! python3 "$pinned"; then
    echo "fetch: the suites need the network once, to fill $suites" >&2
    return 1
  fi
}

# The files of stdin's lines, `SHA256 NAME`, each at URL/NAME, into the folder DIR.
fetch_into() {
  local url=$1 dir=$2 sum name
  while read -r sum name; do
    echo "$sum $url/$name $dir/$name"
  done | fetch
}

fetch_limbo() {
  limbo=$suites/limbo-${limbo_rev:0:8}.json
  fetch <<<"56799cefd65fc9e0bdb9cb0f97fce6734533b45df3de4fc17fdc7b7b79654fca \
https://raw.githubusercontent.com/C2SP/x509-limbo/$limbo_rev/limbo.json $limbo"
}

fetch_harness() {
  harness=$suites/limbo-${limbo_rev:0:8}-gocryptox509
  fetch_into "https://raw.githubusercontent.com/C2SP/x509-limbo/$limbo_rev/harness/gocryptox509" "$harness" <<'EOF'
2f1cc1576de1efb34ac9ddfb547e0e17bf42a0efe3eb91ee3a4409375caa5c5b main.go
6a379fdb0cbcd8c1f22ffa9707fa295ff397f539fc167e8f4ead5524db0719d6 schema.go
14210bf09977363ac83a97bd7e5bdab61c653e3224002fe2880310505fc8ddc5 go.mod
a3bc34a9696901be015ad796fdc97220b6f561ca76912c1606e367918e6c8493 go.sum
EOF
}

wycheproof_sums="fe61d25f90e1bde4461d00eafe61049e5f29bd999f36b766df9cda90906ad53d  chacha20_poly1305_test.json
35c3f5231cf25cc640b524d403461deee9e49441d5d915a3a25b2c8ff5adbe7d  x25519_test.json
648f16d077caf2400d02331ca51f44744c72c799830c8d0595d0b18b6dd9f886  ecdh_secp256r1_ecpoint_test.json
2d201cfa61d1bf95e6f5d07d96634b4a348b31e8eaa277ad7c8d09677b7a743f  hmac_sha256_test.json
28b9776e979dd755d852ca471043ea6cedce8b15f7a28abdf6ea9efd982b43c0  hmac_sha384_test.json
bb2b462a38b251cb52a2aede706d6d4b62b26864f4e80c95497507ddb07c5f1e  hkdf_sha256_test.json
69ff6ea3657bb9c1b8cdffbbb4e7832353d08fd15c0d9997b03f7a6b180e3678  hkdf_sha384_test.json
985e5ecc172e181eaf49e89508b9470dcf478002eb7e8559c707eb42dc97dfe7  aes_gcm_test.json
b6c90477bdb4a6fc8ee3d1f7b2c0b69a8dfffab34718abaa6cabd71cc2ba1207  hmac_sha512_test.json
bb9a21f4e86041caf5d7792b030349f8ff289087f195b2fbc0fc0afc39deca6f  hkdf_sha512_test.json
b521c6180a862247986392d3cb49b511fc7fe790e75bee236f84e36ca290c7c0  hmac_sha1_test.json
f157dae1e46582db5d13d2e9133e4e3334f3151b2f95eff421f11aa7a548a930  hkdf_sha1_test.json
182db4f3e230f6f9fa9f800d2a614dede30284b8e8438bbfe1171905402e9332  ecdsa_secp256r1_sha256_test.json
c60de693930e386c3a5472d08081623ef8504decc54b38ac01ec6b2a2575c986  ecdsa_secp256r1_sha256_p1363_test.json
8e940baad7c6172c58c8f354b10366d307be43a3cb82a5880cb46686c3e8f858  ecdsa_secp256r1_sha512_test.json
95c41daca2101540641cc13ccab128d67ad665eaf8349896434e1e6a0c5c68fc  ecdsa_secp256r1_sha512_p1363_test.json
8a5b3ae1760975143414811f13588c24d951d9d8c904195087ba327591dfe9cc  ecdsa_secp384r1_sha384_test.json
e27344bf6daae75fa19663620883809f91c79fc4b4420eff9eae8036b34476be  ecdsa_secp384r1_sha384_p1363_test.json
660c948e5433279ecdf966e8a1386b69ecec618efc1ff00269e85aa9dc84f0a6  ecdsa_secp384r1_sha256_test.json
f44bae32e419fc75c5b5af751cff4e35145cfbcc24944e378d5f30889d310513  ecdsa_secp384r1_sha512_test.json
d994c43b997760ce51c4bbae4a974bf9f9c61db2c4b0e454c3999179de7aae46  ecdsa_secp384r1_sha512_p1363_test.json
94a917b01ff50fb874cfc05bf29b4af44868d944a6558201cf18380da93fb393  rsa_signature_2048_sha256_test.json
c571c105d261c0ff588a2888a529f152563fb3b77894b7620d4e4f8f934f2c1d  rsa_signature_2048_sha384_test.json
16ea24b039905d054bdb6004f5fd179374e150b7b6d73a7ba654b6d00eab12ef  rsa_signature_2048_sha512_test.json
0f5f18cabfaad3e2792e82f7e9882f8999049b456714de924b8a5e202f61ca43  rsa_signature_3072_sha256_test.json
73499ee649d8fb703b3f0f455fa36f7682fde677c590a736958ebce05ab27dae  rsa_signature_3072_sha384_test.json
09aa3336fdb7be216180ce944ca7b2a052e1de38c210435c19506327d4a36ebd  rsa_signature_3072_sha512_test.json
957aca128e30bd02c8982f8ca482d6521d16683f4bbc3f193cdfd4c8f04bc667  rsa_signature_4096_sha256_test.json
bc26f16b9fc9a90628864d3d1111ef48a4bd00b9d4870bfab88ff326e309e073  rsa_signature_4096_sha384_test.json
9d6e67b1eb0d7040db411835238efd20e9302399a258bdff82de3f38e0f2855a  rsa_signature_4096_sha512_test.json
86df4075b4ce5954726abfa00cc19ebe8b608d6d99094d5e123d6a3a86568bd9  rsa_signature_8192_sha256_test.json
382c2795790021798099bc8e94d0f078ef1f78787f5c7a87aaa25b5556efacff  rsa_signature_8192_sha384_test.json
c9e5463742d192b5ff1108538841d4d302fd799604a051d09db5f496f2f851f7  rsa_signature_8192_sha512_test.json
94876cebcf1841e6848034a9b6ac6b6354d9ff233d6e3e64ac2a6258dba1773d  rsa_pss_2048_sha1_mgf1_20_params_test.json
96d13ecdc356a24aec01dcbef7c5a15458b78373283113c294a60f8ddf717b29  rsa_pss_2048_sha1_mgf1_20_test.json
3c3cc9f83b8fc16d6234468cbef249b118728e5763ce92eb43e5b7f1b50991d9  rsa_pss_2048_sha256_mgf1_0_params_test.json
b22a8d9a2e7e47f681d0ff1d1a55455daaf325d989c64ad005f848bd50b9b4c0  rsa_pss_2048_sha256_mgf1_0_test.json
d22d10a3ac770f8318a590a0ef1e41dd9b00538f57f6c446ce658e99528f89c9  rsa_pss_2048_sha256_mgf1_32_params_test.json
7f6efafc160f4816b96cbf1c12188a31051d7e3f001e27505d9edb5f2a0e325c  rsa_pss_2048_sha256_mgf1_32_test.json
8099d28e300c86cf1cac2ab09cd777186b5ecc0f555d7c178c665b4ff3c08307  rsa_pss_2048_sha256_mgf1sha1_20_test.json
66d464778b0b2f683a1d1a20e94f77e9472b8cc393b45f423fa08a48e677063c  rsa_pss_2048_sha384_mgf1_48_test.json
5634bcc6fde231f2572e251c03c1d548a0c9ee5813c7343b9dc26b9068ab61ec  rsa_pss_2048_sha512_224_mgf1_28_test.json
5682afaef4c4013dbd5c89d73b234f5a10e2eaaa6c3b54927d711cd893214e58  rsa_pss_2048_sha512_256_mgf1_32_test.json
842aeb908eeb6c2a9c384cbc2d9179aa6e8d31052ba3e5835795e512693e9929  rsa_pss_2048_sha512_mgf1sha256_32_params_test.json
41b800089958ee0abb726d3261368ec0c9efd758ee116329c05a6bfd20fed480  rsa_pss_2048_shake128_test.json
6c94843f5ffd957c793a163c3e795d5ee3d3a280b64aa6656253faca53b1e931  rsa_pss_2048_shake256_test.json
29680dac6b482c0aaaae9829ef62c4a28a659266ab7be7e858e2b6f1496ba01b  rsa_pss_3072_sha256_mgf1_32_params_test.json
cca48433e6d1accb57f65b3396c4f4dd93c776467101c3f0948e74c283fd4749  rsa_pss_3072_sha256_mgf1_32_test.json
77bcd3e839f079825ab2659c294d05fbc27672993403b0d57b65ec7187a31d36  rsa_pss_3072_shake128_test.json
d2bcb9f1663bee0b52adca2afaa11913a3ce5e68406259aa596ac29f7641296b  rsa_pss_3072_shake256_test.json
e627cbf5139a01e0a446c4fe15911f6268224fdd3ef4a1eb714b3942b5686410  rsa_pss_4096_sha256_mgf1_32_test.json
d632649a7630f7c267eda576714ca11cf0ff068d6622f576b8701f923c112577  rsa_pss_4096_sha384_mgf1_48_test.json
441cb394da0dd37998758014de859644db276611992f057423ac7a1c90013f06  rsa_pss_4096_sha512_mgf1_32_params_test.json
af1e1c1c593edf91be3e9880927231d57f9df082f2d8caec2a61d9874ade101f  rsa_pss_4096_sha512_mgf1_32_test.json
bcac95454269a5599ae9de4e5f595a985b59471a1a32ec7fdfc50b8b129eb2cc  rsa_pss_4096_sha512_mgf1_64_params_test.json
c93ceaa56a190c9fd4707441c5c6a75839f108202d88aec891697f9623042547  rsa_pss_4096_sha512_mgf1_64_test.json
270adae9e3250a3761efb5171bd42f00fe87126bae55c450e7070d719cb2742a  rsa_pss_4096_shake256_test.json
02c876f0170b5fc1251a9221b290667b87673f6ae75c8dfd6878158107f537ef  rsa_pss_misc_params_test.json
1fac515f67fea8ccbf44ea08fde2de00cd76169f774a54ce2994c9963c31e84f  rsa_pss_misc_test.json
c59c067ae794c343df575dd90f6f7458f51881b11a22d6e9d8677c8d9ee21e90  mlkem_768_test.json
fde5abe284396f4cb3c4610b90d680f0b57782e94c3365c97aee59e24881ebe4  mlkem_768_keygen_seed_test.json
e4438ab7d4dd7b6ace7165e45aeed4403082f981f86300c8369f69d3d071060a  mlkem_768_semi_expanded_decaps_test.json"
fetch_wycheproof() {
  local dir=$suites/wycheproof-${wycheproof_rev:0:8} sum name
  fetch_into "https://raw.githubusercontent.com/C2SP/wycheproof/$wycheproof_rev/testvectors_v1" "$dir" <<<"$wycheproof_sums"
  files=()
  while read -r sum name; do
    files+=("$dir/$name")
  done <<<"$wycheproof_sums"
}

# GitHub's tarball of the commit (75 MB), checked, then only the runner's module unpacked
# (7 MB: go.mod, go.sum, ssl/test/runner, util/testresult) and the tarball deleted; the
# tree's `.sha256` holds the tarball's sum, so a tree half unpacked, or of another pin, is
# unpacked again.
fetch_bogo() {
  bogo=$suites/boringssl-${bogo_rev:0:8}
  if [ "$(cat "$bogo/.sha256" 2>/dev/null)" = "$bogo_sum" ]; then
    return
  fi
  local tarball=$suites/boringssl-${bogo_rev:0:8}.tar.gz
  fetch <<<"$bogo_sum https://github.com/google/boringssl/archive/$bogo_rev.tar.gz $tarball"
  local top=boringssl-$bogo_rev
  rm -rf "$bogo" "$bogo.tmp"
  mkdir -p "$bogo.tmp"
  tar -xzf "$tarball" -C "$bogo.tmp" --strip-components=1 \
    "$top/go.mod" "$top/go.sum" "$top/ssl/test/runner" "$top/util/testresult"
  echo "$bogo_sum" >"$bogo.tmp/.sha256"
  mv "$bogo.tmp" "$bogo"
  rm -f "$tarball"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  fetch_limbo
  fetch_harness
  fetch_wycheproof
  fetch_bogo
  # What the suites build, not `go mod download`: that takes 30 times as much for BoringSSL's other tools.
  (cd "$harness" && go list -deps . >/dev/null)
  (cd "$bogo" && go list -deps -test ./ssl/test/runner >/dev/null)
fi
