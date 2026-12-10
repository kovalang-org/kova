#!/bin/sh
# Install Kova: download the release archive for this machine, check its SHA-256, unpack it into
# ~/.kova and link `kova` into ~/.local/bin.
#
#   curl -fsSL https://raw.githubusercontent.com/kovalang-org/kova/main/install.sh | sh
#
# Rerun it to update. Settings, all optional, from the environment:
#
#   KOVA_VERSION       the version to install, such as 0.1.0 (default: the latest release)
#   KOVA_INSTALL       the directory the archive is unpacked into (default: ~/.kova); replaced on update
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
    install=${KOVA_INSTALL:-${HOME:?HOME is not set}/.kova}
    bin=${KOVA_BIN_DIR:-$HOME/.local/bin}
    if [ -n "${KOVA_DOWNLOAD_URL:-}" ]; then
        base=${KOVA_DOWNLOAD_URL%/}
    elif [ -n "$version" ]; then
        base=$repo/releases/download/v$version
    else
        base=$repo/releases/latest/download
    fi
    archive=kova-$target.tar.gz

    # An existing directory is replaced only if it holds a Kova install, never a directory of someone else's.
    if [ -e "$install" ] && ! { [ -f "$install/kova" ] && [ -d "$install/kova-runtime" ]; }; then
        fail "$install exists and isn't a Kova install; remove it or set KOVA_INSTALL to another directory"
    fi
    parent=$(dirname "$install")
    mkdir -p "$parent" "$bin"
    # The work directory sits beside the install, on the same file system, so the final move is a rename.
    work=$(mktemp -d "$parent/.kova-install.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 130' INT TERM

    say "Downloading Kova ${version:-(latest)} for $target"
    download "$base/$archive" "$work/$archive"
    download "$base/SHA256SUMS" "$work/SHA256SUMS"
    want=$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$work/SHA256SUMS")
    [ -n "$want" ] || fail "SHA256SUMS lists no $archive"
    got=$(sha256 "$work/$archive")
    [ "$got" = "$want" ] || fail "$archive's SHA-256 is $got, but SHA256SUMS says $want"

    mkdir "$work/unpacked"
    tar xzf "$work/$archive" -C "$work/unpacked" || fail "couldn't unpack $archive"
    new=$work/unpacked/kova-$target
    "$new/kova" version >/dev/null 2>&1 || fail "the downloaded kova doesn't run here: $("$new/kova" version 2>&1 | head -n 1)"

    if [ -e "$install" ]; then
        mv "$install" "$work/old"
    fi
    mv "$new" "$install" || { [ ! -e "$work/old" ] || mv "$work/old" "$install"; fail "couldn't move Kova into $install"; }
    ln -sf "$install/kova" "$bin/kova"
    say "Installed $("$install/kova" version) in $install"
    say "Linked $bin/kova"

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
            say "  fish_add_path $bin"
        else
            say "  export PATH=\"$bin:\$PATH\""
        fi
        ;;
    esac
    say ""
    say "Get started: kova init hello && cd hello && kova run"
}

main "$@"
