#!/usr/bin/env bash
# Usage: tools/tls_suites/wycheproof.sh [kova] [--update]
# Wycheproof (C2SP/wycheproof, pinned below, testvectors_v1) through std::crypto: each test of
# the files below, a line each (wycheproof.py lines), run by wycheproof_kova, a Kova program
# over std::crypto, and judged (wycheproof.py report): a valid case accepted with Wycheproof's
# output, an invalid one rejected, never a panic. The report, each file's counts and what
# std::crypto did with each `acceptable` case, and the tests of the groups it doesn't run,
# skipped with why (`aes_gcm_test`'s nonces of other than 96 bits, AES-192; signatures
# hashed with other than SHA-256, SHA-384 or SHA-512, PSS's MGF1 with another hash than the
# message's, or its salt of another length than the hash's), must be wycheproof.expected;
# `--update` rewrites that instead. Exits 1 on a difference or a failure.
# Needs python3, curl (the first run only: the files are fetched once into
# $XDG_CACHE_HOME/kova/suites/, sha256-checked, never vendored), sha256sum, a C compiler, and
# a CPU that runs AES-GCM (`crypto::aes_gcm_available()`): wycheproof.expected is such a
# machine's, where the AES-GCM tests run.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kova=$(realpath "${1:-$here/../../zig-out/bin/kova}")
update=${2:-}

rev=65ca494727a52944c204441c860b039e6786b99b
sums="
fe61d25f90e1bde4461d00eafe61049e5f29bd999f36b766df9cda90906ad53d  chacha20_poly1305_test.json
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
e4438ab7d4dd7b6ace7165e45aeed4403082f981f86300c8369f69d3d071060a  mlkem_768_semi_expanded_decaps_test.json
"
suites=${XDG_CACHE_HOME:-$HOME/.cache}/kova/suites/wycheproof-${rev:0:8}
mkdir -p "$suites"
files=()
while read -r sum name; do
  [ -n "$name" ] || continue
  file=$suites/$name
  if [ ! -f "$file" ] || ! echo "$sum  $file" | sha256sum -c --quiet - 2>/dev/null; then
    curl -sSfL -o "$file.tmp" "https://raw.githubusercontent.com/C2SP/wycheproof/$rev/testvectors_v1/$name"
    echo "$sum  $file.tmp" | sha256sum -c --quiet -
    mv "$file.tmp" "$file"
  fi
  files+=("$file")
done <<<"$sums"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 "$here/wycheproof.py" lines "${files[@]}" >"$work/lines.txt"
(cd "$work" && "$kova" build --out-dir=. --release "$here/wycheproof_kova/wycheproof_kova.kova" >/dev/null)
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
