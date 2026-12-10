# Sourced by the suites' scripts: `fetch URL SHA256 PATH` leaves URL's bytes at PATH, fetched
# once into $XDG_CACHE_HOME/kova/suites/ and sha256-checked (never vendored);
# `fetch_limbo` sets $limbo to x509-limbo's limbo.json at $limbo_rev (C2SP/x509-limbo,
# Apache-2.0); `fetch_bogo` sets $bogo to the part of BoringSSL at $bogo_rev that BoGo, its
# TLS test runner, needs (google/boringssl, Apache-2.0). Needs curl (the first run
# only), sha256sum, tar.
suites=${XDG_CACHE_HOME:-$HOME/.cache}/kova/suites
limbo_rev=b12423782a88abead01141fa6582254e3eb49e74
# The last commit whose go.mod a Go 1.26 builds (the next asks for 1.27).
bogo_rev=784fcafc464b219638e1e7dcad923d7476093ab0
bogo_sum=2c5c15d661a782095676744b033ab733628e3f1fe4b9fcac09d1912248c796a1

# Suites that start together on an empty cache each fetch into a file of their own, then move
# it into place: one never moves away another's half-checked download.
fetch() {
  local url=$1 sum=$2 file=$3
  if [ ! -f "$file" ] || ! echo "$sum  $file" | sha256sum -c --quiet - 2>/dev/null; then
    mkdir -p "$(dirname "$file")"
    local tmp=$file.$$.tmp
    if ! curl -sSfL -o "$tmp" "$url"; then
      echo "fetch: $url failed; the suites need the network once, to fill $suites" >&2
      rm -f "$tmp"
      return 1
    fi
    if ! echo "$sum  $tmp" | sha256sum -c --quiet -; then
      rm -f "$tmp"
      return 1
    fi
    mv "$tmp" "$file"
  fi
}

fetch_limbo() {
  limbo=$suites/limbo-${limbo_rev:0:8}.json
  fetch "https://raw.githubusercontent.com/C2SP/x509-limbo/$limbo_rev/limbo.json" \
    56799cefd65fc9e0bdb9cb0f97fce6734533b45df3de4fc17fdc7b7b79654fca "$limbo"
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
  fetch "https://github.com/google/boringssl/archive/$bogo_rev.tar.gz" "$bogo_sum" "$tarball"
  local top=boringssl-$bogo_rev
  rm -rf "$bogo" "$bogo.tmp"
  mkdir -p "$bogo.tmp"
  tar -xzf "$tarball" -C "$bogo.tmp" --strip-components=1 \
    "$top/go.mod" "$top/go.sum" "$top/ssl/test/runner" "$top/util/testresult"
  echo "$bogo_sum" >"$bogo.tmp/.sha256"
  mv "$bogo.tmp" "$bogo"
  rm -f "$tarball"
}
