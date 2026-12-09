// x509_go: Go's side of the x509 differential (x509_diff.sh).
//
//	go run . list LIMBO_JSON BUNDLE_PEM > certs.txt
//	go run . fields certs.txt BUNDLE_PEM > go.txt
//
// `list` writes one line per distinct certificate of limbo's test cases and of the system
// bundle, `NAME BASE64-DER`, named after the first place it appears: `limbo:<id>:<role><n>`
// (role `t` trusted, `i` intermediate, `leaf`) or `system:<n>`. `fields` parses each with
// crypto/x509 and prints the fields std::x509 reads, in the format x509_kova prints, or
// `NAME error: <why>`; then `bundle: N certificates`, those of the bundle's CERTIFICATE
// blocks, each parsed.
package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"os"
	"sort"
	"strings"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: x509_go list LIMBO_JSON BUNDLE_PEM | fields CERTS_TXT BUNDLE_PEM")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "list":
		list(os.Args[2], os.Args[3])
	case "fields":
		fields(os.Args[2])
		bundle(os.Args[3])
	default:
		os.Exit(2)
	}
}

type limbo struct {
	Testcases []struct {
		ID                     string   `json:"id"`
		TrustedCerts           []string `json:"trusted_certs"`
		UntrustedIntermediates []string `json:"untrusted_intermediates"`
		PeerCertificate        string   `json:"peer_certificate"`
	} `json:"testcases"`
}

func list(limboPath, bundlePath string) {
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	seen := map[[32]byte]bool{}
	emit := func(name string, der []byte) {
		h := sha256.Sum256(der)
		if seen[h] {
			return
		}
		seen[h] = true
		fmt.Fprintf(out, "%s %s\n", name, base64.StdEncoding.EncodeToString(der))
	}
	data, err := os.ReadFile(limboPath)
	check(err)
	var l limbo
	check(json.Unmarshal(data, &l))
	skipped := 0
	for _, tc := range l.Testcases {
		one := func(role string, n int, text string) {
			block, _ := pem.Decode([]byte(text))
			if block == nil {
				skipped++
				return
			}
			emit(fmt.Sprintf("limbo:%s:%s%d", tc.ID, role, n), block.Bytes)
		}
		for n, c := range tc.TrustedCerts {
			one("t", n, c)
		}
		for n, c := range tc.UntrustedIntermediates {
			one("i", n, c)
		}
		one("leaf", 0, tc.PeerCertificate)
	}
	bundle, err := os.ReadFile(bundlePath)
	check(err)
	for n := 0; ; n++ {
		var block *pem.Block
		block, bundle = pem.Decode(bundle)
		if block == nil {
			break
		}
		if block.Type == "CERTIFICATE" {
			emit(fmt.Sprintf("system:%d", n), block.Bytes)
		}
	}
	if skipped > 0 {
		fmt.Fprintf(os.Stderr, "x509_go: %d limbo certificates aren't PEM, skipped\n", skipped)
	}
}

func bundle(path string) {
	data, err := os.ReadFile(path)
	check(err)
	n := 0
	for {
		var block *pem.Block
		block, data = pem.Decode(data)
		if block == nil {
			break
		}
		if block.Type != "CERTIFICATE" {
			continue
		}
		_, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			fmt.Printf("bundle error: %s\n", err)
			return
		}
		n++
	}
	fmt.Printf("bundle: %d certificates\n", n)
}

func fields(path string) {
	f, err := os.Open(path)
	check(err)
	defer f.Close()
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	in := bufio.NewScanner(f)
	in.Buffer(make([]byte, 1<<20), 1<<24)
	for in.Scan() {
		name, text, _ := strings.Cut(in.Text(), " ")
		der, err := base64.StdEncoding.DecodeString(text)
		check(err)
		c, err := x509.ParseCertificate(der)
		if err != nil {
			fmt.Fprintf(out, "%s error: %s\n", name, err)
			continue
		}
		fmt.Fprintf(out, "%s %s\n", name, line(c))
	}
	check(in.Err())
}

// The fields std::x509 reads, as x509_kova prints them.
func line(c *x509.Certificate) string {
	var b strings.Builder
	w := func(format string, args ...any) { fmt.Fprintf(&b, format, args...) }
	w("v=%d serial=%x sig=%s", c.Version, c.SerialNumber.Bytes(), signature(c.SignatureAlgorithm))
	w(" from=%d to=%d", c.NotBefore.Unix(), c.NotAfter.Unix())
	w(" issuer=%x subject=%x key=%s", c.RawIssuer, c.RawSubject, key(c.PublicKey))
	if c.BasicConstraintsValid {
		path := "-"
		if c.MaxPathLen >= 0 {
			path = fmt.Sprint(c.MaxPathLen)
		}
		w(" bc=%t:%s", c.IsCA, path)
	} else {
		w(" bc=-")
	}
	w(" ku=%d", c.KeyUsage)
	var eku []string
	for _, u := range c.ExtKeyUsage {
		eku = append(eku, extKeyUsageOIDs[u])
	}
	for _, o := range c.UnknownExtKeyUsage {
		eku = append(eku, o.String())
	}
	w(" eku=%s dns=%s", sorted(eku), joined(c.DNSNames))
	var ips []string
	for _, ip := range c.IPAddresses {
		ips = append(ips, hex.EncodeToString(ip))
	}
	w(" ip=%s", joined(ips))
	w(" pdns=%s xdns=%s", joined(c.PermittedDNSDomains), joined(c.ExcludedDNSDomains))
	var pip, xip []string
	for _, r := range c.PermittedIPRanges {
		pip = append(pip, hex.EncodeToString(r.IP)+"/"+hex.EncodeToString(r.Mask))
	}
	for _, r := range c.ExcludedIPRanges {
		xip = append(xip, hex.EncodeToString(r.IP)+"/"+hex.EncodeToString(r.Mask))
	}
	w(" pip=%s xip=%s", joined(pip), joined(xip))
	w(" aki=%s ski=%s", orDash(hex.EncodeToString(c.AuthorityKeyId)), orDash(hex.EncodeToString(c.SubjectKeyId)))
	w(" crit=%s", sorted(unhandled(c)))
	w(" tbs=%d signature=%x", len(c.RawTBSCertificate), c.Signature)
	return b.String()
}

// The extensions marked critical that std::x509 doesn't read: Go's unhandled ones, those
// Go reads and std::x509 doesn't (policies, policy mappings and constraints, inhibit any
// policy, CRL distribution points, authority information access). Name constraints on
// email addresses or URIs aren't among them: Go reads them, and std::x509 keeps the kinds
// they are on, refusing a certificate below with a name of such a kind (as rustls-webpki).
func unhandled(c *x509.Certificate) []string {
	var out []string
	for _, o := range c.UnhandledCriticalExtensions {
		out = append(out, o.String())
	}
	readByGo := map[string]bool{
		"2.5.29.31": true, "2.5.29.32": true, "2.5.29.33": true, "2.5.29.36": true,
		"2.5.29.54": true, "1.3.6.1.5.5.7.1.1": true,
	}
	for _, e := range c.Extensions {
		if !e.Critical {
			continue
		}
		id := e.Id.String()
		if readByGo[id] {
			out = append(out, id)
		}
	}
	return out
}

func signature(a x509.SignatureAlgorithm) string {
	switch a {
	case x509.SHA256WithRSA:
		return "crypto::SignatureAlgorithm.RsaPkcs1Sha256"
	case x509.SHA384WithRSA:
		return "crypto::SignatureAlgorithm.RsaPkcs1Sha384"
	case x509.SHA512WithRSA:
		return "crypto::SignatureAlgorithm.RsaPkcs1Sha512"
	case x509.SHA256WithRSAPSS:
		return "crypto::SignatureAlgorithm.RsaPssSha256"
	case x509.SHA384WithRSAPSS:
		return "crypto::SignatureAlgorithm.RsaPssSha384"
	case x509.SHA512WithRSAPSS:
		return "crypto::SignatureAlgorithm.RsaPssSha512"
	case x509.ECDSAWithSHA256:
		return "crypto::SignatureAlgorithm.EcdsaSha256Der"
	case x509.ECDSAWithSHA384:
		return "crypto::SignatureAlgorithm.EcdsaSha384Der"
	case x509.ECDSAWithSHA512:
		return "crypto::SignatureAlgorithm.EcdsaSha512Der"
	}
	return "null"
}

func key(k any) string {
	switch k := k.(type) {
	case *rsa.PublicKey:
		return fmt.Sprintf("rsa:%x:%d", k.N.Bytes(), k.E)
	case *ecdsa.PublicKey:
		point := elliptic.Marshal(k.Curve, k.X, k.Y)
		switch k.Curve {
		case elliptic.P256():
			return fmt.Sprintf("p256:%x", point)
		case elliptic.P384():
			return fmt.Sprintf("p384:%x", point)
		}
	}
	return "other"
}

var extKeyUsageOIDs = map[x509.ExtKeyUsage]string{
	x509.ExtKeyUsageAny:                            "2.5.29.37.0",
	x509.ExtKeyUsageServerAuth:                     "1.3.6.1.5.5.7.3.1",
	x509.ExtKeyUsageClientAuth:                     "1.3.6.1.5.5.7.3.2",
	x509.ExtKeyUsageCodeSigning:                    "1.3.6.1.5.5.7.3.3",
	x509.ExtKeyUsageEmailProtection:                "1.3.6.1.5.5.7.3.4",
	x509.ExtKeyUsageIPSECEndSystem:                 "1.3.6.1.5.5.7.3.5",
	x509.ExtKeyUsageIPSECTunnel:                    "1.3.6.1.5.5.7.3.6",
	x509.ExtKeyUsageIPSECUser:                      "1.3.6.1.5.5.7.3.7",
	x509.ExtKeyUsageTimeStamping:                   "1.3.6.1.5.5.7.3.8",
	x509.ExtKeyUsageOCSPSigning:                    "1.3.6.1.5.5.7.3.9",
	x509.ExtKeyUsageMicrosoftServerGatedCrypto:     "1.3.6.1.4.1.311.10.3.3",
	x509.ExtKeyUsageNetscapeServerGatedCrypto:      "2.16.840.1.113730.4.1",
	x509.ExtKeyUsageMicrosoftCommercialCodeSigning: "1.3.6.1.4.1.311.2.1.22",
	x509.ExtKeyUsageMicrosoftKernelCodeSigning:     "1.3.6.1.4.1.311.61.1.1",
}

func sorted(xs []string) string {
	sort.Strings(xs)
	return joined(xs)
}

func joined(xs []string) string {
	if len(xs) == 0 {
		return "-"
	}
	return strings.Join(xs, ",")
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "x509_go:", err)
		os.Exit(1)
	}
}
