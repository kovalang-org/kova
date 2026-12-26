#!/usr/bin/env bash
# needs: curl google-chrome firefox pgrep ps python3
# linux-only: it finds the browser's processes by /proc's command lines
# x86-64-only: every host writes the same pages, and Chrome for Linux is for x86-64 alone
# variants: chrome firefox c
# emscripten (c): the C beside these tests is compiled and linked by it
# `kova test` in a browser: what it prints beside the same tests on this machine; pages that call JavaScript, leave and
# loop; a request to end; who is answered; and nothing left behind.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
kova=$1 scratch=$3
# browser NAME: it is NAME from now on, started by a script that notes its directory.
browser() {
    export KOVA_BROWSER=$scratch/$1
    local program=$1
    [ "$1" = firefox ] || program=google-chrome
    printf '#!/bin/sh\necho "$TMPDIR" >> "%s"\nexec %s "$@"\n' "$scratch/started" $program > "$KOVA_BROWSER"
    chmod +x "$KOVA_BROWSER"
}

# tests STATUS NAME [FLAG...]: the tests of the package NAME in the browser end with STATUS; `$NAME.txt` has what they print.
tests() {
    local wanted=$1 name=$2 status=0
    shift 2
    (cd "$here/$name" && "$kova" test --target=browser-wasm "$@") > "$scratch/$name.txt" 2> "$scratch/$name.err" || status=$?
    [ "$status" = "$wanted" ] || { cat "$scratch/$name.txt" "$scratch/$name.err"; exit 1; }
    clean
}

# Nothing of a run is left: neither its directory, which each browser's is in, nor a process that names it.
clean() {
    [ -s "$scratch/started" ]
    local dir
    while read -r dir; do
        dir=$(dirname -- "$dir")
        [ ! -e "$dir" ] || { ls -lR "$dir"; exit 1; }
        ! pgrep -fa -- "$dir" || exit 1
    done < "$scratch/started"
    rm "$scratch/started"
}

if [ "$4" = c ]; then
    # The same promises, streams and panic checks as without C, in the tests that also call C.
    cp -R "$here/with_c" "$scratch/with_c"
    cp -R "$here/calls/js" "$here/calls/js.js" "$scratch/with_c/"
    cp "$here/calls/src/"*.kova "$scratch/with_c/src/"
    for name in chrome firefox; do
        browser $name
        tests 1 with_c
        # Check every write of the stack pointer as tasks start, suspend, resume and end.
        (cd "$scratch/with_c" && EMCC_CFLAGS=-sSTACK_OVERFLOW_CHECK=2 "$kova" test --target=browser-wasm --name='calls C' \
            --name='a promise and a stream whose errors Kova catches' --name='a throw' --name='changes its page' \
            --name='fetches from the test page' --name='a filter panics while main waits')
        clean
        sed "/^    replay: /d" "$scratch/with_c.txt" | diff "$here/with_c.txt" -
    done
    # A slow module doesn't use the test's time. Once it starts, even a busy loop has a limit.
    echo '{ const until = performance.now() + 2500; while (performance.now() < until) {} }' > "$scratch/slow.js"
    status=0
    (cd "$scratch/with_c" && EMCC_CFLAGS="--pre-js $scratch/slow.js" "$kova" test --target=browser-wasm --release \
        --internal-test-timeout=2 --name=loops --name='calls C') > "$scratch/slow.txt" || status=$?
    cat "$scratch/slow.txt"
    [ "$status" = 1 ]
    grep -q '^pass .*"calls C"' "$scratch/slow.txt"
    grep -A1 '^FAIL .*"loops"' "$scratch/slow.txt" | grep -q 'test timed out'
    clean
    exit
fi
browser "$4"

# As on this machine, but for the replay line's target.
for mode in "" --release; do
    tests 1 plain $mode
    (cd "$here/plain" && "$kova" test --no-cache $mode) > "$scratch/native.txt" || true
    sed 's/ --target=browser-wasm//' "$scratch/plain.txt" | diff "$scratch/native.txt" -
done
tests 0 plain --name=passes --name=waits
[ "$(tail -n 1 "$scratch/plain.txt")" = "2 of 7 tests (.): 2 passed" ]

# Loading and reporting each take more than a second. The test itself does not.
tests 0 clock --internal-test-timeout=1

# A page of its own for each test, and a new browser after one that left or was stopped.
tests 1 calls --internal-test-timeout=2
# Without the calls that led to an error of JavaScript's, which each browser writes in its own way.
sed -E '/^    replay: /d; /^ +(at .*\(?|.*@)(js|app\.js|wasm:)/d' "$scratch/calls.txt" | diff "$here/calls.txt" -

# The address of a run's pages is a secret, and so is all behind it.
(cd "$here/calls" && exec "$kova" test --target=browser-wasm --name=loops) > "$scratch/loops.txt" 2>&1 &
loops=$!
for _ in $(seq 1200); do
    [ ! -s "$scratch/started" ] || break
    sleep 0.1
done
read -r profile < "$scratch/started"
[ "$(stat -c %a "$profile")" = 700 ]
address=$(sed 's/.*url=\([^"]*\).*/\1/' "$profile/start.html")
secret=$(basename -- "$(dirname -- "${address%%\?*}")")
[ ${#secret} = 32 ]
# Other users can read what a process was started with.
! pgrep -f -- "$secret" || exit 1
file=${address%/*}/app.js
status() { curl --silent --output /dev/null --write-out '%{http_code}' --noproxy '*' "$@"; }
[ "$(status "$file")" = 200 ]
[ "$(status -H 'Host: example.com' "$file")" = 404 ]
[ "$(status "http://localhost:${file#http://127.0.0.1:}")" = 404 ]
[ "$(status "${file%/*/*}/00000000000000000000000000000000/app.js")" = 404 ]
[ "$(status "${file%/*/*}/")" = 404 ]

# A request to end ends the browser too. (Bash has what it starts beside it ignore an interrupt.)
kill -TERM "$loops"
ended=0
wait "$loops" || ended=$?
[ "$ended" != 0 ] || { cat "$scratch/loops.txt"; exit 1; }
clean

# Also an uncatchable kill, an interrupt or a closed terminal while the page is already running.
python3 -B "$here/lifetime.py" "$kova" "$4" "$scratch"

# A name that doesn't say which options it takes starts nothing.
cp "$KOVA_BROWSER" "$scratch/other"
status=0
(cd "$here/plain" && KOVA_BROWSER=$scratch/other "$kova" test --target=browser-wasm) 2> "$scratch/other.err" || status=$?
[ "$status" = 1 ] && grep -q "doesn't say which options it takes" "$scratch/other.err" && [ ! -e "$scratch/started" ]

# A browser that isn't one.
printf '#!/bin/sh\necho "$TMPDIR" >> "%s"\necho "no display" >&2\nexit 3\n' "$scratch/started" > "$scratch/no-chrome"
chmod +x "$scratch/no-chrome"
KOVA_BROWSER=$scratch/no-chrome tests 1 plain
diff - "$scratch/plain.txt" <<'TEXT'
error: the browser didn't run the tests: it exited with code 3, and wrote:
no display
`KOVA_BROWSER` names another one
TEXT
