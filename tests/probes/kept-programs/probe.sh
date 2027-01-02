#!/usr/bin/env bash
# What kova keeps of a program with nothing set: where, when not, and that an unchanged build, kept code and a clean build agree.
# links-linux (targets): builds a program for Linux on any host
# needs: python3 git cc
# variants: places edits files embed program release linker c-side shared targets workers
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/kept-programs.py" "$1" "$3" "$4"
