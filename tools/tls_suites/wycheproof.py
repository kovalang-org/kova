#!/usr/bin/env python3
"""Wycheproof's JSON to one test a line, and the runner's outcomes to the report
`wycheproof.expected` holds (wycheproof.sh).

  wycheproof.py lines FILE.json...   one line a test, for wycheproof_kova:
      NAME RESULT KIND FIELD...   NAME = FILE:tcId, RESULT = valid | invalid | acceptable,
      each field lowercase hex, `-` for none, or a number; flags last, `flags=A,B`
        aead KEY IV AAD MSG CT TAG                 (chacha20_poly1305_test)
        aes-gcm KEY IV AAD MSG CT TAG              (aes_gcm_test; AES-128 or -256 by the key)
        skip WHY...                                a test of a group std::crypto doesn't run
        x25519 PRIVATE PUBLIC SHARED               (x25519_test)
        ecdh-p256 PRIVATE PUBLIC SHARED            (ecdh_secp256r1_ecpoint_test: PRIVATE 32
                                                   bytes, big-endian; PUBLIC as sent, 0x04 x y)
        hmac-sha256|hmac-sha384 KEY MSG TAG BITS   (hmac_*_test; BITS the tag's length)
        hkdf-sha256|hkdf-sha384 IKM SALT INFO SIZE OKM
          (and -sha1 and -sha512 of both)
        ecdsa-CURVE-HASH POINT MSG SIG             (ecdsa_secp256r1_*_test, ecdsa_secp384r1_*_test:
                                                   CURVE p256 or p384; SIG DER)
        ecdsa-p1363-CURVE-HASH POINT MSG SIG       (*_p1363_test: SIG r then s)
        rsa-pkcs1-HASH N E MSG SIG                 (rsa_signature_*_test)
        rsa-pss-HASH N E SALT MSG SIG              (rsa_pss_*_test; SALT in bytes)
          HASH sha256, sha384 or sha512; POINT uncompressed; N and E big-endian
        mlkem SEED EK C K                          (mlkem_768_test: the key pair of SEED, d then
                                                   z, then the secret of the ciphertext C)
        mlkem-keygen SEED EK DK                    (mlkem_768_keygen_seed_test)
        mlkem-decaps DK C K                        (mlkem_768_semi_expanded_decaps_test: a
                                                   decapsulation key given)
  wycheproof.py report LINES OUTCOMES   the report: per file its tests and how many passed,
      then the tests skipped, by why, then each `acceptable` case and what std::crypto did
      with it, then each failure.
      OUTCOMES holds the runner's `NAME accepted`, `NAME rejected: WHY` or `NAME wrong: WHAT`
      (accepted with another output than Wycheproof's). A valid case passes accepted, an
      invalid one rejected, an acceptable one either; none passes wrong. A case the runner
      rejects itself, a length a type of std::crypto can't hold, or an input a function
      panics on, an HKDF output past 255 hashes or an ML-KEM seed of other than 64 bytes
      (`can't hold` in WHY), is listed too: std::crypto never sees it.
"""
import collections
import json
import os
import sys

def hexes(*xs):
    return [x if x else "-" for x in xs]


def aes_gcm_skip(group):
    """Why std::crypto doesn't run an AES-GCM group, or None: TLS's AES-GCM suites take
    a 128- or 256-bit key and a 96-bit nonce, a 128-bit tag."""
    if group["keySize"] not in (128, 256):
        return f"AES-{group['keySize']}: no TLS cipher suite uses it, and crypto::AeadAlgorithm has none"
    if group["ivSize"] != 96:
        return f"a nonce of {group['ivSize']} bits: TLS's are 96, the [12]u8 seal and open take"
    if group["tagSize"] != 128:
        return f"a tag of {group['tagSize']} bits: TLS's are 128, the one seal writes"
    return None


# The hashes a signature check of std::crypto takes, by Wycheproof's names.
HASHES = {"SHA-256": "sha256", "SHA-384": "sha384", "SHA-512": "sha512"}
# Their lengths, an RSA-PSS salt's.
SIZES = {"SHA-256": 32, "SHA-384": 48, "SHA-512": 64}

# The hashes of HMAC and HKDF, crypto::HashAlgorithm's, by Wycheproof's names.
HMACS = {"HMACSHA1": "sha1", "HMACSHA256": "sha256", "HMACSHA384": "sha384", "HMACSHA512": "sha512"}
HKDFS = {"HKDF-SHA-1": "sha1", "HKDF-SHA-256": "sha256", "HKDF-SHA-384": "sha384", "HKDF-SHA-512": "sha512"}

# The curves crypto::PublicKey verifies ECDSA over, by Wycheproof's names.
CURVES = {"secp256r1": "p256", "secp384r1": "p384"}


def signature_skip(group):
    """Why std::crypto doesn't verify a signature group, or None: it hashes with SHA-256,
    SHA-384 or SHA-512, and PSS's MGF1 with the message's hash and a salt of its length, as
    TLS 1.3's schemes and the certificates std::x509 reads do."""
    sha = group["sha"]
    if sha not in HASHES:
        return f"{sha}: a signature check of std::crypto takes TLS 1.3's signature hashes only, SHA-256, SHA-384 and SHA-512"
    if group.get("mgf", "MGF1") != "MGF1" or group.get("mgfSha", sha) != sha:
        return f"MGF1 with {group['mgfSha']} under {sha}: crypto::PublicKey.verify's RSA-PSS takes one hash for both, as TLS 1.3's rsa_pss_* and a certificate's RSA-PSS do"
    if "sLen" in group and group["sLen"] != SIZES[sha]:
        return f"a salt of {group['sLen']} bytes under {sha}: crypto::SignatureAlgorithm's RSA-PSS takes the hash's length, {SIZES[sha]}, as TLS 1.3's rsa_pss_* and JOSE's PS256 do"
    return None


def lines(paths):
    for path in paths:
        name = os.path.basename(path).removesuffix(".json")
        doc = json.load(open(path))
        algorithm = doc["algorithm"]
        for group in doc["testGroups"]:
            for t in group["tests"]:
                head = [f"{name}:{t['tcId']}", t["result"]]
                if algorithm == "CHACHA20-POLY1305":
                    fields = ["aead"] + hexes(t["key"], t["iv"], t["aad"], t["msg"], t["ct"], t["tag"])
                elif algorithm == "AES-GCM":
                    why = aes_gcm_skip(group)
                    fields = ["skip", why] if why else ["aes-gcm"] + hexes(t["key"], t["iv"], t["aad"], t["msg"], t["ct"], t["tag"])
                elif algorithm == "XDH":
                    if group["curve"] != "curve25519":
                        raise SystemExit(f"{path}: curve {group['curve']}")
                    fields = ["x25519"] + hexes(t["private"], t["public"], t["shared"])
                elif algorithm == "ECDH":
                    if group["curve"] != "secp256r1" or group["encoding"] != "ecpoint":
                        raise SystemExit(f"{path}: curve {group['curve']}, encoding {group['encoding']}")
                    # Wycheproof's private key is an integer, a 0 first where its top bit is
                    # set; a key share's scalar is 32 bytes.
                    private = int(t["private"], 16).to_bytes(32, "big").hex()
                    fields = ["ecdh-p256"] + hexes(private, t["public"], t["shared"])
                elif algorithm in ("ECDSA", "RSASSA-PKCS1-v1_5", "RSASSA-PSS"):
                    why = signature_skip(group)
                    fields = ["skip", why] if why else signature(doc, group, t)
                elif algorithm in HMACS:
                    fields = ["hmac-" + HMACS[algorithm]] + hexes(t["key"], t["msg"], t["tag"]) + [str(group["tagSize"])]
                elif algorithm in HKDFS:
                    fields = ["hkdf-" + HKDFS[algorithm]] + hexes(t["ikm"], t["salt"], t["info"]) + [str(t["size"])] + hexes(t["okm"])
                elif algorithm == "ML-KEM":
                    fields = mlkem(path, group, t)
                else:
                    raise SystemExit(f"{path}: algorithm {algorithm}")
                print(" ".join(head + fields + ["flags=" + ",".join(t.get("flags", []))]))


def signature(doc, group, t):
    """The fields of a signature test whose group signature_skip doesn't skip."""
    hash = HASHES[group["sha"]]
    key = group["publicKey"]
    if doc["algorithm"] == "ECDSA":
        if key["curve"] not in CURVES:
            raise SystemExit(f"curve {key['curve']}")
        form = "ecdsa-p1363-" if doc["schema"].startswith("ecdsa_p1363") else "ecdsa-"
        return [form + CURVES[key["curve"]] + "-" + hash] + hexes(key["uncompressed"], t["msg"], t["sig"])
    if doc["algorithm"] == "RSASSA-PKCS1-v1_5":
        return ["rsa-pkcs1-" + hash] + hexes(key["modulus"], key["publicExponent"], t["msg"], t["sig"])
    return ["rsa-pss-" + hash] + hexes(key["modulus"], key["publicExponent"]) + [str(group["sLen"])] + hexes(t["msg"], t["sig"])


def mlkem(path, group, t):
    """The fields of an ML-KEM-768 test, by its group's type."""
    if group["parameterSet"] != "ML-KEM-768":
        raise SystemExit(f"{path}: parameter set {group['parameterSet']}")
    if group["type"] == "MLKEMTest":
        return ["mlkem"] + hexes(t["seed"], t.get("ek", ""), t["c"], t["K"])
    if group["type"] == "MLKEMKeyGen":
        return ["mlkem-keygen"] + hexes(t["seed"], t["ek"], t["dk"])
    if group["type"] == "MLKEMDecapsValidationTest":
        return ["mlkem-decaps"] + hexes(t["dk"], t["c"], t.get("K", ""))
    raise SystemExit(f"{path}: group type {group['type']}")


def spans(ids):
    """`1-3,7` for the tcIds 1, 2, 3, 7."""
    out = []
    for i in sorted(int(x) for x in ids):
        if out and out[-1][1] == i - 1:
            out[-1][1] = i
        else:
            out.append([i, i])
    return ",".join(f"{a}" if a == b else f"{a}-{b}" for a, b in out)


def report(lines_path, outcomes_path):
    tests = {}
    order = []
    skips = {}
    for line in open(lines_path):
        words = line.split()
        tests[words[0]] = (words[1], words[-1].removeprefix("flags="))
        order.append(words[0])
        if words[2] == "skip":
            skips[words[0]] = " ".join(words[3:-1])
    outcomes = {}
    for line in open(outcomes_path):
        name, _, outcome = line.rstrip("\n").partition(" ")
        outcomes[name] = outcome
    files = collections.OrderedDict()
    skipped = collections.OrderedDict()
    acceptable = []
    unseen = []
    failures = []
    for name in order:
        result, flags = tests[name]
        note = f"  # {flags}" if flags else ""
        outcome = outcomes.get(name, "no outcome: the runner stopped before it")
        count = files.setdefault(name.split(":")[0], [0, 0, 0])
        count[0] += 1
        if name in skips:
            count[2] += 1
            skipped.setdefault((name.split(":")[0], skips[name]), []).append(name.split(":")[1])
        elif outcome.startswith(("wrong", "no outcome")):
            failures.append(f"FAIL {name} {result}: {outcome}{note}")
        elif result == "acceptable":
            acceptable.append(f"{name} {outcome}{note}")
            count[1] += 1
        elif (result == "valid") == (outcome == "accepted"):
            count[1] += 1
            if "can't hold" in outcome:
                unseen.append(f"{name} {outcome}{note}")
        else:
            failures.append(f"FAIL {name} {result}: {outcome}{note}")
    print("# Wycheproof through std::crypto (wycheproof.sh): each file's tests and how many passed,")
    print("# a valid case accepted with Wycheproof's output, an invalid one rejected; then each")
    print("# `acceptable` case, either is right, and what std::crypto did; then any failure.")
    for f, (n, passed, skip) in files.items():
        print(f"{f}: {n} tests, {passed} passed, {n - passed - skip} failed, {skip} skipped")
    print("# skipped, by why: tests of groups std::crypto doesn't run, by their tcId")
    for (f, why), ids in skipped.items():
        print(f"{f}: {len(ids)} tests ({spans(ids)}): {why}")
    print("# acceptable")
    for a in acceptable:
        print(a)
    print("# rejected by wycheproof_kova itself, before any call: a length std::crypto's types can't hold,")
    print("# or an input a function panics on, the caller's mistake: an HKDF output past 255 hashes")
    print("# (hkdf_expand), an ML-KEM seed of other than 64 bytes (mlkem768_keys)")
    for u in unseen:
        print(u)
    for f in failures:
        print(f)
    return 1 if failures else 0


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "lines":
        lines(sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "report":
        sys.exit(report(sys.argv[2], sys.argv[3]))
    else:
        sys.exit(__doc__)
