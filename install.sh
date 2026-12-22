#!/bin/sh
# Install Kova: download the release archive for this machine, check its SHA-256, unpack it into a new
# directory under ~/.kova/versions and link `kova` into ~/.local/bin.
#
#   curl -fsSL https://raw.githubusercontent.com/kovalang-org/kova/main/install.sh | sh
#
# Rerun it to update. An installed version is never changed, so commands still running keep their files:
# only the link moves. Older versions stay until you delete them. To uninstall, delete the link, then ~/.kova.
# Settings, all optional, from the environment:
#
#   KOVA_VERSION       the version to install, such as 0.1.0 (default: the latest release)
#   KOVA_INSTALL       the directory that keeps the versions, in versions/ (default: ~/.kova)
#   KOVA_BIN_DIR       the directory `kova` is linked into (default: ~/.local/bin)
#   KOVA_DOWNLOAD_URL  where the archives and SHA256SUMS are (default: the GitHub release of the version)
#
# Needs curl or wget, tar, gzip, and sha256sum or shasum. Supported: Linux on x86-64 or arm64 with glibc
# 2.34 or later, and macOS 15 or later on Apple silicon.

# Everything is in functions that run only on the last line, so a download cut short runs nothing.
set -eu

repo=https://github.com/kovalang-org/kova

say() { printf '%s\n' "$*"; }
fail() {
    printf 'kova install: %s\n' "$*" >&2
    exit 1
}
has() { command -v "$1" >/dev/null 2>&1; }

# The archive's platform name for this machine, after checking the OS is new enough.
platform() {
    os=$(uname -s)
    arch=$(uname -m)
    case $os in
    Linux)
        case $arch in
        x86_64 | amd64) arch=x86_64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) fail "Linux on $arch isn't supported: Kova runs on x86-64 and arm64" ;;
        esac
        check_glibc
        echo "linux-$arch"
        ;;
    Darwin)
        # A shell under Rosetta reports x86_64 on Apple silicon.
        if [ "$arch" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then
            arch=arm64
        fi
        [ "$arch" = arm64 ] || fail "macOS on $arch isn't supported: Kova runs on Apple silicon"
        major=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)
        if [ -n "$major" ] && [ "$major" -lt 15 ] 2>/dev/null; then
            fail "Kova needs macOS 15 or later; this Mac runs $(sw_vers -productVersion)"
        fi
        echo macos-arm64
        ;;
    *) fail "$os isn't supported: Kova runs on Linux and macOS" ;;
    esac
}

# `kova` links GNU's C library dynamically, from 2.34 on. Unknown (no getconf): carry on, and the
# `kova version` run after unpacking tells.
check_glibc() {
    if has ldd && ldd --version 2>&1 | grep -qi musl; then
        fail "Kova needs GNU's C library (glibc 2.34 or later); this system uses musl"
    fi
    glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
    [ -n "$glibc" ] || return 0
    set -- $glibc
    if [ "$1" -lt 2 ] || { [ "$1" -eq 2 ] && [ "$2" -lt 34 ]; }; then
        fail "Kova needs glibc 2.34 or later (Ubuntu 22.04, Debian 12, RHEL 9); this system has $1.$2"
    fi
}

download() {
    url=$1 out=$2
    if has curl; then
        curl --proto '=https,file' --tlsv1.2 -fsSL --retry 3 -o "$out" "$url"
    elif has wget; then
        wget -q -O "$out" "$url"
    else
        fail "needs curl or wget to download $url"
    fi || fail "couldn't download $url"
}

# Makes the directory $1 if it is missing. The setting $2 names another.
writable() {
    mkdir -p "$1" 2>/dev/null && [ -w "$1" ] && [ -x "$1" ] ||
        fail "can't write to $1; make it writable or set $2 to a directory that is"
}

sha256() {
    if has sha256sum; then
        sha256sum "$1" | cut -d' ' -f1
    elif has shasum; then
        shasum -a 256 "$1" | cut -d' ' -f1
    else
        fail "needs sha256sum or shasum to check the download"
    fi
}

main() {
    for tool in tar gzip; do has "$tool" || fail "needs $tool"; done
    target=$(platform)
    version=${KOVA_VERSION:-}
    version=${version#v}
    root=${KOVA_INSTALL:-${HOME:?HOME is not set}/.kova}
    bin=${KOVA_BIN_DIR:-${HOME:?HOME is not set}/.local/bin}
    if [ -n "${KOVA_DOWNLOAD_URL:-}" ]; then
        base=${KOVA_DOWNLOAD_URL%/}
    elif [ -n "$version" ]; then
        base=$repo/releases/download/v$version
    else
        base=$repo/releases/latest/download
    fi
    archive=kova-$target.tar.gz

    writable "$root/versions" KOVA_INSTALL
    writable "$bin" KOVA_BIN_DIR
    unset CDPATH # with it, `cd` prints
    root=$(cd "$root" && pwd -P)
    bin=$(cd "$bin" && pwd)
    versions=$root/versions
    if [ -d "$bin/kova" ] || [ -e "$bin/kova-runtime" ]; then
        fail "$bin holds a Kova install or a directory named kova; set KOVA_BIN_DIR to another directory"
    fi
    if [ -e "$bin/kova" ] && [ ! -h "$bin/kova" ]; then
        fail "$bin/kova is a file this script didn't make; move it away or set KOVA_BIN_DIR to another directory"
    fi
    # What an install that was killed left. None still running is this old.
    find "$versions" -maxdepth 1 -name '.install.*' -mtime +1 -exec rm -rf {} + || true
    # Each is beside what it becomes, on the same file system, so that putting it there is a rename.
    work=$(mktemp -d "$versions/.install.XXXXXX")
    link=$bin/.kova.${work##*.}
    trap 'rm -rf "$work" "$link"' EXIT
    trap 'exit 130' HUP INT TERM

    say "Downloading Kova ${version:-(latest)} for $target"
    download "$base/$archive" "$work/$archive"
    download "$base/SHA256SUMS" "$work/SHA256SUMS"
    want=$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$work/SHA256SUMS")
    [ -n "$want" ] || fail "SHA256SUMS lists no $archive"
    got=$(sha256 "$work/$archive")
    [ "$got" = "$want" ] || fail "$archive's SHA-256 is $got, but SHA256SUMS says $want"

    tar xzf "$work/$archive" -C "$work" || fail "couldn't unpack $archive"
    new=$work/kova-$target
    built=$("$new/kova" version 2>&1) || fail "the downloaded kova doesn't run here: $(printf '%s\n' "$built" | head -n 1)"
    version=$(printf '%s\n' "$built" | awk '{ print $2; exit }')
    case $version in
    0.1.0) ;; # has no `kova verify`
    *) "$new/kova" verify || fail "the downloaded Kova is damaged; run this again" ;;
    esac

    # A version already here and undamaged is linked again, not copied again.
    dir=
    for old in "$versions/$version".*; do
        if [ -x "$old/kova" ] && diff -r "$new" "$old" >/dev/null 2>&1; then dir=$old; fi
    done
    if [ -z "$dir" ]; then
        dir=$versions/$version.${work##*.}
        [ ! -e "$dir" ] || fail "$dir exists; run this again"
        mv "$new" "$dir"
    fi
    # `ln -sf` would remove the old link first, leaving a moment with no `kova`.
    was=$(readlink "$bin/kova" 2>/dev/null || true)
    ln -s "$dir/kova" "$link"
    mv -f "$link" "$bin/kova"
    say "Installed $built in $dir"
    case $was in
    "" | "$root"/*) say "Linked $bin/kova" ;;
    *) say "Linked $bin/kova, which was a link to $was" ;;
    esac

    # Only what is a whole install: KOVA_INSTALL may name a directory with other things in it.
    others=
    for old in "$versions"/*; do
        if [ -f "$old/kova" ] && [ -d "$old/kova-runtime" ] && [ "$old" != "$dir" ]; then
            others="$others
  $old"
        fi
    done
    # Where 0.1.0's installer put Kova.
    if [ -f "$root/kova" ] && [ -d "$root/kova-runtime" ]; then
        others="$others
  $root/kova
  $root/kova-runtime"
    fi
    if [ -n "$others" ]; then
        say ""
        say "Other installs are kept for commands still using them. Once none is, you can delete:$others"
    fi

    case ":$PATH:" in
    *":$bin:"*)
        found=$(command -v kova || true)
        if [ -n "$found" ] && [ "$found" != "$bin/kova" ]; then
            say ""
            say "Note: \`kova\` on your PATH is $found, which comes before $bin"
        fi
        ;;
    *)
        case ${SHELL:-} in
        */zsh) rc='~/.zshrc' ;;
        */bash) rc='~/.bashrc' ;;
        */fish) rc='~/.config/fish/config.fish' ;;
        *) rc='your shell profile' ;;
        esac
        say ""
        say "$bin isn't on your PATH. Add it, for example to $rc:"
        if [ "$rc" = "~/.config/fish/config.fish" ]; then
            say "  fish_add_path \"$bin\""
        else
            say "  export PATH=\"$bin:\$PATH\""
        fi
        ;;
    esac
    say ""
    say "Get started: kova init hello && cd hello && kova run"
}

main "$@"
