#!/usr/bin/env python3
"""x509-limbo's JSON to one case a line, and the outcomes to what limbo.expected lists
(limbo.sh).

  limbo.py lines LIMBO_JSON [NOW]   one line a case, for limbo_kova and fuzz_kova:
      ID EXPECTED TIME NAME ROOTS PEER INTERMEDIATE...
        EXPECTED SUCCESS | FAILURE; TIME the validation time in seconds from 1970, NOW
        (else now) where limbo gives none; NAME the expected peer name, a DNS name or an IP address;
        ROOTS the number of trusted certificates, then each, then the peer's, then the
        untrusted intermediates, each its DER in base64
      ID EXPECTED skip WHY...   a case std::x509 doesn't run
  limbo.py openssl LIMBO_JSON WORK   each case run, through `openssl verify`, its files
      under WORK/openssl while it runs: `ID SUCCESS` or `ID FAILURE: WHY`
  limbo.py report LINES KOVA GO_JSON OPENSSL EXPECTED   KOVA holds limbo_kova's `ID SUCCESS`
      or `ID FAILURE: WHY`, GO_JSON limbo's Go harness's results, OPENSSL `openssl`'s lines.
      A case passes where limbo_kova's outcome is limbo's expected result; it differs where
      Go and OpenSSL both ran it and both disagree with limbo_kova. Prints each case that
      doesn't pass, a skip included, and isn't in EXPECTED as `ID  # why`, each that differs
      and isn't there as `differs ID  # why`, and each listed that no longer is; exits 1 on
      any. Last, the counts, and the cases listed by why.
"""
import base64
import collections
import concurrent.futures
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import time


def der(pem):
    body = re.search(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem, re.S)
    return base64.b64encode(base64.b64decode(body.group(1))).decode()


def seconds(text):
    """An RFC 3339 time in whole seconds from 1970, a fraction dropped: limbo_kova makes
    a std::Timestamp of them for x509::verify, as a certificate's validity is to the second."""
    return int(datetime.datetime.fromisoformat(text).timestamp())


def skip(tc):
    """Why std::x509 doesn't run a case, or None."""
    if tc["validation_kind"] != "SERVER":
        return "a client's certificate: a TLS client verifies a server's only"
    features = tc.get("features") or []
    if "has-crl" in features:
        return "a CRL: no revocation, as Go"
    if "has-mldsa" in features:
        return "ML-DSA: no such signature in std::crypto"
    if tc["max_chain_depth"] is not None:
        return "a chain depth of its own: x509::verify's is fixed, 10 certificates"
    if tc["expected_peer_name"] is None:
        return "no peer name: a TLS client always verifies one"
    if tc["signature_algorithms"] or tc["key_usage"] not in ([], ["digitalSignature"]):
        return "a key usage or signature algorithm of its own: x509::verify has a TLS server's"
    if tc["extended_key_usage"] not in ([], ["serverAuth"]):
        return "an extended key usage other than serverAuth: x509::verify has a TLS server's"
    return None


def lines(path, now=None):
    now = int(time.time()) if now is None else int(now)
    for tc in json.load(open(path))["testcases"]:
        head = [tc["id"], tc["expected_result"]]
        why = skip(tc)
        if why:
            print(" ".join(head + ["skip", why]))
            continue
        at = now if tc["validation_time"] is None else seconds(tc["validation_time"])
        roots = [der(p) for p in tc["trusted_certs"]]
        rest = [der(tc["peer_certificate"])] + [der(p) for p in tc["untrusted_intermediates"]]
        print(" ".join(head + [str(at), tc["expected_peer_name"]["value"], str(len(roots))] + roots + rest))


def openssl(path, work):
    """Each case limbo_kova runs through `openssl verify`, `ID SUCCESS` or `ID FAILURE: WHY`,
    on as many threads as CPUs."""
    cases = [tc for tc in json.load(open(path))["testcases"] if not skip(tc)]

    def run(i, tc):
        d = os.path.join(work, "openssl", str(i))
        os.makedirs(d)
        args = ["openssl", "verify", "-x509_strict", "-purpose", "sslserver", "-no-CAfile", "-no-CApath", "-no-CAstore"]
        for flag, name, pems in (("-trusted", "roots", tc["trusted_certs"]), ("-untrusted", "intermediates", tc["untrusted_intermediates"])):
            if pems:
                open(f"{d}/{name}.pem", "w").write("".join(pems))
                args += [flag, f"{d}/{name}.pem"]
        name = tc["expected_peer_name"]
        args += ["-verify_ip" if name["kind"] == "IP" else "-verify_hostname", name["value"]]
        if tc["validation_time"] is not None:
            args += ["-attime", str(seconds(tc["validation_time"]))]
        open(f"{d}/peer.pem", "w").write(tc["peer_certificate"])
        r = subprocess.run(args + [f"{d}/peer.pem"], capture_output=True, text=True)
        shutil.rmtree(d)
        if r.returncode == 0:
            return f"{tc['id']} SUCCESS"
        return f"{tc['id']} FAILURE: " + " ".join((r.stderr + r.stdout).split())

    with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
        for line in pool.map(run, range(len(cases)), cases):
            print(line)


def outcomes(path):
    """`ID SUCCESS` or `ID FAILURE: WHY` lines, as a map of each ID to SUCCESS or FAILURE."""
    out = {}
    for line in open(path):
        name, _, outcome = line.rstrip("\n").partition(" ")
        out[name] = outcome.split(":")[0]
    return out


def report(lines_path, kova_path, go_path, openssl_path, expected_path):
    expected = {}
    for line in open(lines_path):
        f = line.split(" ", 3)
        expected[f[0]] = (f[1], f[3].strip() if f[2] == "skip" else None)
    kova = outcomes(kova_path)
    go = {r["id"]: r["actual_result"] for r in json.load(open(go_path))["results"]}
    ssl = outcomes(openssl_path)
    listed, listed_differs = {}, {}
    for line in open(expected_path):
        line = line.strip()
        if line and not line.startswith("#"):
            name, _, why = line.partition("#")
            words = name.split()
            if words[0] == "differs":
                listed_differs[words[1]] = why.strip()
            else:
                listed[words[0]] = why.strip()
    failing, differs = {}, {}
    passed = 0
    for name, (result, why) in expected.items():
        if why is not None:
            failing[name] = f"not run: {why}"
            continue
        outcome = kova.get(name, "no outcome")
        if outcome == result:
            passed += 1
        else:
            failing[name] = f"expected {result}, got {outcome}"
        if go.get(name) in ("SUCCESS", "FAILURE") and go[name] != outcome and ssl[name] != outcome:
            differs[name] = f"x509::verify {outcome}, Go and OpenSSL {go[name]}; limbo expects {result}"
    status = 0
    for found, known, what in ((failing, listed, ""), (differs, listed_differs, "differs ")):
        for name, why in found.items():
            if name not in known:
                print(f"not in limbo.expected: {what}{name}  # {why}")
                status = 1
        for name in known:
            if name not in found:
                print(f"in limbo.expected, no longer so: {what}{name}")
                status = 1
    print(f"limbo: {len(expected)} cases, {passed} passed, {len(failing)} listed; {len(differs)} where x509::verify disagrees with both Go and OpenSSL")
    for why, n in collections.Counter(listed[name] for name in failing if name in listed).most_common():
        print(f"  {n:4}  {why}")
    return status


if __name__ == "__main__":
    if sys.argv[1] == "lines":
        lines(*sys.argv[2:4])
    elif sys.argv[1] == "openssl":
        openssl(sys.argv[2], sys.argv[3])
    else:
        sys.exit(report(*sys.argv[2:7]))
