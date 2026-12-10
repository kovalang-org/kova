# Regex logs

`regex_logs FILE` reads a file of Combined Log Format access logs into memory and matches every line against one anchored regex with named groups: the status class, byte count, hour, request target and user agent. A second regex finds `bot`, `crawler` or `spider`, case-insensitively, in the user agent. The Kova lane uses `std::regex`, the Rust lane the `regex` crate (1.12.2, its dependencies locked in `Cargo.lock`; the build runs offline, so the crates must be in Cargo's cache: `cargo fetch --locked` in `rust/` puts them there), the Go lane the standard library's `regexp`. Rust's and Go's engines are of the same kind as `std::regex`: finite automata with no backtracking. There is no C lane: C has no standard regex engine of that kind.

Output: status classes 1xx–5xx with request and byte totals, the 20 most requested targets (ties in ascending byte order), requests per hour 0–23, then the bot and malformed-line counts. A `-` byte count is zero. LF, CRLF and a final line without a terminator are accepted. The regex checks the shape of each field, not calendar validity; a line it rejects counts as malformed.

`REGEX_LOGS_WORKERS` sets the number of tasks that scan the input in chunks (default: one per CPU). The scoreboard sets it to 1: every row is timed on one CPU, where more workers would only take turns.

The scoreboard row `regex_logs-main` reads 500,000 lines (about 110 MB) from [generate.py](generate.py) with its default seed 962: about 1% malformed lines, 8,000 possible paths with a skew towards hot ones, and mixed agents and statuses. The tools generate the file where they read it and check it against the SHA-256 it had when the expected output was recorded, then check every lane's output against that output's SHA-256.

[verify.py](verify.py) checks a build of each lane against hand-counted fixtures (line endings, invalid bytes, chunk boundaries, ranking ties) at 1, 3 and 16 workers, and the command-line errors. Run it after changing a port:

```sh
python3 bench/regex_logs/verify.py "$(mktemp -d)" KOVA_EXE GO_EXE RUST_EXE
```
