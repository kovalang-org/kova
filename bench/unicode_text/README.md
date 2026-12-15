# Unicode text

One [scoreboard](../README.md) program takes `fold`, `graphemes` or `width`. The Kova, Go and Rust ports each build the same 47,602,452 bytes of valid UTF-8 before the clock: 200,000 lines of 32 space-separated words, with a final LF. For each word, xorshift32 (shifts 13, 17, 5; seed `0x12345678`) selects one of 16 words with its low four bits. About half the words are ASCII (57% of the bytes, including separators); the others include precomposed and combining Latin accents, Greek, Cyrillic, CJK, a ZWJ emoji and a flag. The optional `ascii` argument substitutes same-byte-length ASCII words for the non-ASCII words, keeping the line sizes and running the same kernels. It is a manual comparison, not a scoreboard input.

| Kernel | Kova | Go | Rust |
|---|---|---|---|
| `fold`: map each line and checksum the bytes | `unicode::case_fold` | `cases.Fold().String` (one caser for the run) | `str::to_lowercase` |
| `graphemes`: count extended grapheme clusters per line | `unicode::graphemes` | `uniseg.GraphemeClusterCount` | `graphemes(true).count()` |
| `width`: find each line's display width and its longest whole-cluster prefix within 40 columns | `unicode::width` and `unicode::truncate` | `uniseg.FirstGraphemeClusterInString` gives the clusters and their widths together, so one pass finds both results | `UnicodeWidthStr::width` on the line, and a grapheme walk with `width` per cluster up to the cut |

The programs print the input digest, result digest and elapsed kernel nanoseconds. The input digest is FNV-1a over all bytes, computed before timing. The result mixes the mapped bytes and each line's LF for `fold`, the cluster count per line for `graphemes`, or the total columns and prefix byte length per line for `width`. Integer results are mixed by XOR and multiplication with the same FNV constants. The scoreboard measures whole-process CPU time separately, including setup.

## Where the lanes differ

- **Case.** Kova (Unicode 18.0) and Go `x/text` (Unicode 15.0 with Go 1.26; 17.0 with Go 1.27) use full, locale-independent folding: `Straße` becomes `strasse`, and `ΟΔΟΣ` becomes `οδοσ`. Go's `strings.ToLower` is simple lowercasing, not full folding. Rust's standard library uses full lowercasing (Unicode 17.0 in Rust 1.98), including Final_Sigma: `straße` and `οδος`. It has no full fold; the oracle checks Rust's digest separately. None of the lanes normalizes the text.
- **Graphemes.** Kova and `unicode-segmentation` use Unicode 18.0; Go's `uniseg` uses 15.0 and predates the Indic conjunct rule. The corpus does not exercise that difference.
- **Width.** All three give the corpus the same widths and cuts, and treat East Asian Ambiguous as narrow. Kova takes the maximum width in a cluster (with emoji-presentation handling); `uniseg` has different per-cluster rules, including widths 3 and 4 for the two- and three-em dashes. Rust's `unicode-width` uses Unicode 17.0 and has string-level rules for sequences such as Arabic Lam–Alef, not just widths of isolated grapheme clusters. In this corpus the line widths also equal the sum of the isolated cluster widths.

The ASCII run still computes both the width and the cut. Kova's width and truncate functions scan printable ASCII eight bytes at a time. In `uniseg` both `StringWidth` and `GraphemeClusterCount` walk `FirstGraphemeClusterInString`, which computes a width even if the caller only needs a count. The Go width port uses that same walk to find the cut as well, rather than scanning twice. None of the ports substitutes byte length for a Unicode operation on the ASCII input.

No C lane: its standard library has no equivalent tables and text operations. None of these kernels is in the headline set.

## Run

The ports pin the Unicode libraries in `go.mod`/`go.sum` and `Cargo.toml`/`Cargo.lock`. A fresh cache needs one online fetch, as for the Rust regex port; after that, both the runtime and build measurements build offline. Use Go 1.26 or later and Rust 1.85 or later. If you set `GOMODCACHE` or `CARGO_HOME` explicitly for the fetch, export the same value when running the harness.

From the repository root:

```sh
(cd bench/unicode_text/go && GOENV=off GOWORK=off GOTOOLCHAIN=local go mod download)
cargo fetch --locked --manifest-path bench/unicode_text/rust/Cargo.toml
python3 bench/bench.py bench/out/unicode-text-check --kova "$(command -v kova)" --smoke --only unicode_text
```
