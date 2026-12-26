#!/usr/bin/env bash
# Usage: tools/tls_suites/fuzz.sh /absolute/path/to/kova [--seconds=N] [--seed=N] [--targets="parse pem verify client"]
# The fuzzer of what a peer's bytes reach: fuzz_kova, a
# Kova program over std::x509 and std::tls built with AddressSanitizer and LeakSanitizer
# (`kova build --release --sanitize`: -O2, every check on), mutates real inputs with a seeded
# std::random::PredictableGenerator and runs each target on its own CPU for N seconds (default 12;
# $KOVA_FUZZ_MINUTES=M gives 60 * M): `parse`
# (x509::Certificate.parse of x509-limbo's and the system bundle's certificates), `pem`
# (x509::parse_pem of the bundle's blocks), `verify` (x509::verify of limbo's chains, their
# certificates mutated and repeated, put under the fuzzer's own keys and signed again after a
# mutation, fuzz/src/sign.kova, so the checks after a signature see it) and `client`
# (tls::Connection.client against a fake peer on the simulated network whose flight, sealed
# under the keys it shares with the client, of a suite it draws among those offered, and
# signed under the fuzzer's keys, is mutated; one case in three a TLS 1.2 server's (
# its ServerKeyExchange signed, the client's flight read, its Finished sent), of the rest
# one in three after a mutated HelloRetryRequest, on the group the second ClientHello
# chose; a flight the client must
# accept completes the handshake, and the records after it are mutated; a case panics
# where the client completes on a flight, or reads past a record, it must refuse). Before the
# targets run, the package's tests (`kova test`, some seconds) check that oracle where a case
# found it wrong: a flight it called refused that the client may take; and 500 of `verify`'s
# chains as a client on Windows checks them, which asks the system for a root it lacks: whatever
# the answer, the outcome is that of a client with that root in its list from the start. The seed
# is printed, $KOVA_FUZZ_SEED or --seed sets it: a run of one seed draws the same cases on
# the same `std` and inputs. A case that panics, or that the
# sanitizer stops, fails the run, printed with the report's head and the commands that run
# it alone, as does a case still running a minute after its target's time (a loop that
# never ends: the program checks the time between cases only); a target that passes prints
# its cases and the CPU time they took. No expected file: the expected outcome is none of these.
# The build names the modules of `std` the targets reach with `--internals=`, so a panic in
# them names its own line, not the harness's call into `std`; a case that panics runs again
# in a development build, whose trace names `std`'s functions (design/build.md).
# Needs curl (the first run only: limbo.json, fetch.sh), python3, a C compiler with
# AddressSanitizer (clang, or gcc with libasan).
set -euo pipefail
. "$(dirname "$0")/compiler.sh"
seconds=$((${KOVA_FUZZ_MINUTES:-0} * 60))
[ "$seconds" -gt 0 ] || seconds=12
seed=${KOVA_FUZZ_SEED:-$(od -An -N8 -tu8 /dev/urandom | tr -d ' ')}
targets="parse pem verify client"
for arg in "$@"; do
  case $arg in
    --seconds=*) seconds=${arg#--seconds=} ;;
    --minutes=*) [ "${arg#--minutes=}" -gt 0 ] && seconds=$((${arg#--minutes=} * 60)) ;;
    --seed=*) seed=${arg#--seed=} ;;
    --targets=*) targets=${arg#--targets=} ;;
    *) echo "fuzz: unknown argument $arg" >&2; exit 2 ;;
  esac
done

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
if [ -z "$bundle" ]; then
  echo "fuzz: no system bundle of roots found; set SSL_CERT_FILE" >&2
  exit 1
fi

work=$(mktemp -d)
pids=()
cleanup() {
  # macOS's bash 3.2 calls an empty array unbound under `set -u`.
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT
# Limbo's cases a line each, at a fixed time where a case has none: a seed draws the same
# cases on any day.
python3 "$here/limbo.py" lines "$limbo" 1767225600 >"$work/lines.txt"
# The modules of `std` the targets reach: their panics name their own lines.
internals="--internals=std::der --internals=std::x509 --internals=std::crypto --internals=std::tls"
(cd "$work" && kova build --out-dir=. --release --sanitize $internals "$here/fuzz" >/dev/null)
export KOVA_FUZZ_LINES=$work/lines.txt KOVA_FUZZ_BUNDLE=$bundle KOVA_FUZZ_SEED=$seed
if ! kova test --release $internals "$here/fuzz" >"$work/tests.out" 2>&1; then
  echo "fuzz: the fuzzer's own tests failed:"
  head -n 30 "$work/tests.out" | sed 's/^/  /'
  exit 1
fi

echo "fuzz: seed $seed, $seconds s a target: $targets"
# Each target's run prints `TARGET CASE` before each case: the last line names the case that
# failed. LeakSanitizer reports at the exit, for the run whole: a leak names no case.
limit=$((seconds + 60))
for t in $targets; do
  (
    TIMEFORMAT=%U+%S
    { time timeout "$limit" "$work/fuzz" "$t" "$work/lines.txt" "$bundle" run "$seed" "$seconds" 2>"$work/$t.err" |
      tail -n 2 >"$work/$t.out"; } 2>"$work/$t.cpu"
  ) &
  pids+=($!)
done
failed=0
for i in "${!pids[@]}"; do
  t=$(echo $targets | cut -d' ' -f$((i + 1)))
  status=0
  wait "${pids[$i]}" || status=$?
  if [ $status -eq 0 ] && [ ! -s "$work/$t.err" ]; then
    echo "fuzz: $(tail -n 1 "$work/$t.out"), $(awk -F+ '{ printf "%d", $1 + $2 + 0.5 }' "$work/$t.cpu") CPU-s"
  else
    failed=1
    case_seed=$(tail -n 1 "$work/$t.out" | awk -v t="$t" '$1 == t && NF == 2 { print $2 }')
    echo "fuzz: $t failed, case ${case_seed:-unknown} of seed $seed:"
    if [ $status -eq 124 ]; then
      echo "  still running $limit s after the start: the case never ends"
    fi
    head -n 30 "$work/$t.err" | sed 's/^/  /'
    if [ -n "$case_seed" ] && [ $status -ne 124 ] && grep -q '^panic: ' "$work/$t.err"; then
      # A release build's panic names its line alone; a development build's adds the trace.
      [ -x "$work/dev/fuzz" ] || (mkdir -p "$work/dev" && cd "$work/dev" && kova build --out-dir=. --sanitize $internals "$here/fuzz" >/dev/null) || true
      echo "  in a development build:"
      # The braces' stderr takes bash's own line on the abort.
      { timeout 300 "$work/dev/fuzz" "$t" "$work/lines.txt" "$bundle" case "$case_seed" 2>&1 >/dev/null; } 2>/dev/null | head -n 30 | sed 's/^/  /' || true
    fi
    echo "  again alone, in a scratch directory:"
    echo "  kova build --out-dir=. --release --sanitize $internals $here/fuzz"
    echo "  python3 $here/limbo.py lines $limbo 1767225600 >lines.txt"
    echo "  ./fuzz $t lines.txt $bundle case ${case_seed:-SEED}"
  fi
done
pids=()
exit $failed
