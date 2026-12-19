#!/bin/sh
# The runner starts each action in a directory named after its case, including
# development and formatter copies. It creates the numbered trace before spawn
# and waits for this process before creating the next one (skips count too).
set -eu
root=${0%/*}
if [ "$1" = build ]; then
    # Builds run in a product directory. Their last argument is the absolute
    # source under the original case or its development copy.
    for source do :; done
    case $source in
        "$root"/tmpdir/cases/*/tmp/dev-copy/*) source=${source#*/tmp/dev-copy/} ;;
        "${root%/*}"/input/*) source=${source#"${root%/*}"/input/*/} ;;
        *) exec "$root/bin/kova" "$@" ;; # shared C warmup
    esac
    source=${source%%/*}
else
    # PWD can name a symlink supplied to the program. Leave it intact,
    # but use the physical case name to find the runner's trace.
    source=$(pwd -P)
fi
case_dir=$root/receipts/${source##*/}
if [ -d "$case_dir/0" ]; then
    n=0
    while [ -d "$case_dir/$((n+1))" ]; do n=$((n+1)); done
    action=$case_dir/$n
    export KOVA_INTERNAL_CHECKED_BODIES="$action/bodies.tsv"
    image=yes
    if [ "$1" = check ]; then image=no; fi
    for arg do
        case $arg in
            --) break ;;
            --release|--sanitize|--sanitize=*|--target=*) image=no; break ;;
        esac
    done
    if [ "$image" = yes ]; then
        export KOVA_INTERNAL_RESULT_HASHES="$action/hashes"
        export KOVA_INTERNAL_RESULT_HASHES_ALL=1 KOVA_INTERNAL_STD_PACK_DIFF=1
    fi
    # A signal can kill the launcher before it flushes either receipt. As in
    # the emission pass, capture that compilation without starting the program.
    if [ "$1" = run ]; then
        IFS= read -r label < "$action/label" || :  # labels have no final newline
        case $label in
            *'& kill -'*)
                KOVA_INTERNAL_RESULT_HASHES="$action/hashes" KOVA_INTERNAL_RESULT_HASHES_ONLY=1 \
                    "$root/bin/kova" "$@" </dev/null >/dev/null 2>&1 || rm -f "$action/hashes" "$action/bodies.tsv"
                unset KOVA_INTERNAL_CHECKED_BODIES KOVA_INTERNAL_RESULT_HASHES \
                    KOVA_INTERNAL_RESULT_HASHES_ALL KOVA_INTERNAL_STD_PACK_DIFF
                ;;
        esac
    fi
fi
exec "$root/bin/kova" "$@"
