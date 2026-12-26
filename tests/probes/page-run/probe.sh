#!/usr/bin/env bash
# needs: curl google-chrome firefox
# x86-64-only: every host serves the same pages, and Chrome for Linux is for x86-64 alone
# variants: serve errors chrome firefox c
# emscripten (c): the program's C is compiled and linked by it
# `kova run` for a page: which files it serves and to whom, an edit at the next load, and in Chrome and Firefox what the page
# prints; a program with C that reads a file of the page's; and that a build has the same files.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
kova=$1 scratch=$3
cp -R "$here/page" "$here/with_c" "$scratch"
running=()
trap end EXIT

# Ends what is still running, and gives a browser's other processes the time to follow it.
end() {
    [ ${#running[@]} != 0 ] || return 0
    kill "${running[@]}" 2> /dev/null || true
    wait "${running[@]}" 2> /dev/null || true
    sleep 1
}

# until COMMAND...: waits for it to succeed.
until_it() {
    for _ in $(seq 300); do
        ! "$@" || return 0
        sleep 0.1
    done
    cat "$scratch"/*.out "$scratch"/*.err
    exit 1
}

# start NAME: `kova run` of that package at $address, which writes to NAME.out and NAME.err.
start() {
    : > "$scratch/$1.out"
    : > "$scratch/$1.err"
    (cd "$scratch/$1" && exec "$kova" run) >> "$scratch/$1.out" 2>> "$scratch/$1.err" &
    running+=($!)
    until_it grep -q '^serving http' "$scratch/$1.err"
    address=$(sed -n 's/^serving \(.*\) until Ctrl-C$/\1/p' "$scratch/$1.err")
}

# open BROWSER: the browser, without a window, at $address.
open() {
    mkdir "$scratch/profile"
    if [ "$1" = chrome ]; then
        google-chrome --headless=new --no-first-run --password-store=basic --user-data-dir="$scratch/profile" "$address" > /dev/null 2>&1 &
    else
        firefox --headless --no-remote --profile "$scratch/profile" "$address" > /dev/null 2>&1 &
    fi
    running+=($!)
}

get() { curl --silent --path-as-is --noproxy '*' "$@"; }
status() { get --output /dev/null --write-out '%{http_code}' "$@"; }

case $4 in
serve)
    # Beside the page's files are some that aren't to be served.
    printf 'secret' | tee "$scratch/page/web/.env" "$scratch/page/web/img/.hidden" > "$scratch/page/.env"
    start page
    file=${address%/}
    [ "$(get "$address")" = "$(cat "$scratch/page/web/index.html")" ]
    [ "$(get "$file/img/dot.svg")" = "$(cat "$scratch/page/web/img/dot.svg")" ]
    [ "$(status "$file/js/page/js/greet.js")" = 200 ]
    for hidden in .env img/.hidden kova.toml ../kova.toml %2e%2e/kova.toml img/..%2f..%2fkova.toml '..%5ckova.toml' img src/page.kova; do
        [[ $(status "$file/$hidden") = 40[04] ]] || { echo "$hidden is served"; exit 1; }
    done
    # Nor what a link leads to, though the server was there first.
    ln -s "$scratch/page/kova.toml" "$scratch/page/web/linked"
    ln -s "$scratch/page/src" "$scratch/page/web/folder"
    [ "$(status "$file/linked")" = 404 ] && [ "$(status "$file/folder/page.kova")" = 404 ]
    [ "$(status "$address")" = 500 ]
    grep -qE 'error: `web/(linked|folder)` is a symbolic link' "$scratch/page.err"
    rm "$scratch/page/web/linked" "$scratch/page/web/folder"

    # A part of a file, as Safari asks for sound.
    get --include --range 1-3 "$file/img/dot.svg" | tr -d '\r' > "$scratch/part"
    grep -q '^HTTP/1.1 206' "$scratch/part"
    grep -qi "^content-range: bytes 1-3/$(wc -c < "$here/page/web/img/dot.svg")\$" "$scratch/part"
    [ "$(tail -n 1 "$scratch/part")" = svg ]
    [ "$(get --range -7 "$file/img/dot.svg")" = "</svg>" ]

    # A site whose name leads here, and pages of other sites; a navigation builds too.
    [ "$(status -H 'Host: example.com' "$address")" = 403 ]
    [ "$(status "http://localhost:${file##*:}/")" = 200 ]
    for from in cross-site same-site; do
        [ "$(status -H "Sec-Fetch-Site: $from" -H 'Sec-Fetch-Mode: no-cors' "$file/app.js")" = 403 ]
        [ "$(status -H "Sec-Fetch-Site: $from" -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: iframe' "$address")" = 403 ]
        [ "$(status -H "Sec-Fetch-Site: $from" -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' "$address")" = 403 ]
    done
    [ "$(status -H 'Sec-Fetch-Site: none' "$address")" = 200 ]
    [ "$(status -H "Origin: $file" "$file/app.js")" = 200 ]
    [ "$(status -H 'Origin: http://example.com' "$address")" = 403 ]
    # Only its own pages print, and never a terminal's commands.
    say() { status -H 'Content-Type: application/json' -d "{\"lines\":[{\"is_error\":false,\"text\":\"$1\"}]}" "${@:2}" "$file/.kova/printed"; }
    [ "$(say none)" = 403 ]
    [ "$(say other -H 'Origin: http://example.com')" = 403 ]
    [ "$(say '\u001b[31mown' -H "Origin: $file")" = 204 ]
    [ "$(cat "$scratch/page.out")" = "$(printf '\357\277\275[31mown')" ]

    # An edit is there at the next load, an error is told, and what was right again is served again.
    get "$file/app.wasm" | cmp - "$(cd "$scratch/page" && "$kova" build > "$scratch/built" && echo "$scratch/page/kova-out/browser-wasm/dev/app.wasm")"
    sed -i 's/ran to its end/ran on/' "$scratch/page/src/page.kova"
    [ "$(status "$address")" = 200 ]
    get "$file/app.wasm" | grep -q 'ran on'
    echo 'fn' >> "$scratch/page/src/page.kova"
    [ "$(status "$address")" = 500 ]
    grep -q '^src/page.kova:.*: error' "$scratch/page.err"
    [ "$(status -H 'Sec-Fetch-Site: same-origin' -H 'Sec-Fetch-Mode: cors' "$file/index.html")" = 200 ]
    sed -i '$d' "$scratch/page/src/page.kova"
    [ "$(status "$address")" = 200 ]

    # A second one has an address of its own, and the first package's is the same the next day.
    first=$address
    start page
    [ "$address" != "$first" ]
    kill "${running[@]}"
    wait "${running[@]}" || true
    running=()
    start page
    [ "$address" = "$first" ]
    ended=0
    kill "${running[0]}"
    wait "${running[0]}" || ended=$?
    [ "$ended" = 143 ]
    running=()

    # What a build writes is what was served, with nothing of `kova run`'s.
    (cd "$scratch/page/kova-out/browser-wasm/dev" && find . -type f | LC_ALL=C sort) | diff - <(printf './%s\n' \
        app.js app.wasm img/dot.svg index.html js/page/js.js js/page/js/greet.js style.css)
    out=$scratch/page/kova-out/browser-wasm/dev
    grep -Fq 'function $document()' "$out/app.js"
    cmp "$scratch/page/web/index.html" "$out/index.html"
    if grep -q '\.kova/' "$out/app.js"; then exit 1; fi
    # Reusing a build directory doesn't make the old files part of the next build or preview.
    rm "$scratch/page/web/index.html" "$scratch/page/web/style.css"
    (cd "$scratch/page" && "$kova" build) > "$scratch/rebuilt"
    if grep -q style.css "$scratch/rebuilt"; then exit 1; fi
    grep -q 'takes the place' "$out/index.html"
    sed -i 's/name = "page"/name = "renamed"/' "$scratch/page/kova.toml"
    start page
    [ "$address" = "$first" ]
    get "$address" | grep -q '<title>renamed</title>'
    [ "$(status "${address}style.css")" = 404 ]
    cp -R "$scratch/page" "$scratch/second"
    start second
    [ "$address" != "$first" ]
    ;;
errors)
    # fails STATUS TEXT COMMAND...: in the page's package, with that text among its errors.
    fails() {
        local ended=0
        (cd "$scratch/page" && "$kova" "${@:3}") > "$scratch/out" 2> "$scratch/err" || ended=$?
        [ "$ended" = "$1" ] && grep -qF -- "$2" "$scratch/err" || { echo "${*:3}: $ended"; cat "$scratch/err"; exit 1; }
    }
    fails 2 "error: a page's program has no arguments: leave out \`--\`" run -- one
    mkdir "$scratch/page/web/js"
    for name in app.js App.Wasm Browser.Mjs INDEX.HTML js/own.js; do
        touch "$scratch/page/web/$name"
        for command in run build test; do
            fails 1 "error: \`web/$name\` has a name reserved for the page" $command
        done
        rm "$scratch/page/web/$name"
    done
    mkdir "$scratch/dest" "$scratch/untouched"
    ln -s "$scratch/untouched" "$scratch/dest/img"
    fails 1 'img/dot.svg' build --out-dir="$scratch/dest"
    [ ! -e "$scratch/untouched/dot.svg" ]
    ln -s /etc/passwd "$scratch/page/web/img/link"
    fails 1 'error: `web/img/link` is a symbolic link' build
    rm "$scratch/page/web/img/link"
    mv "$scratch/page/web" "$scratch/elsewhere"
    ln -s "$scratch/elsewhere" "$scratch/page/web"
    fails 1 'error: `web` is a symbolic link' run
    # A library has nothing to run.
    printf 'export js fn twice(n: i32) i32 {\n    return n * 2\n}\n' > "$scratch/page/src/page.kova"
    fails 1 'is a library for JavaScript, which has no `fn main` to run: build it with' run
    cp "$scratch/page/src/page.kova" "$scratch/library.kova"
    fails 1 'kova build --target=browser-wasm ../library.kova' run --target=browser-wasm ../library.kova
    # Building one command writes the same folder as building the whole package.
    mkdir -p "$scratch/site/src" "$scratch/site/cmd/second"
    sed 's/"page"/"site"/' "$scratch/page/kova.toml" > "$scratch/site/kova.toml"
    printf 'fn main() {\n}\n' > "$scratch/site/src/site.kova"
    cp "$scratch/site/src/site.kova" "$scratch/site/cmd/second/second.kova"
    (cd "$scratch/site" && "$kova" build && "$kova" build cmd/second) > "$scratch/built"
    if grep -Fq 'function $document()' "$scratch/site/kova-out/browser-wasm/dev/app.js"; then exit 1; fi
    grep -q '<title>site</title>' "$scratch/site/kova-out/browser-wasm/dev/index.html"
    grep -q '<title>second</title>' "$scratch/site/kova-out/browser-wasm/dev/second/index.html"
    ;;
chrome | firefox)
    start page
    open "$4"
    until_it grep -q '^uncaught Error: nobody caught this' "$scratch/page.err"
    diff - "$scratch/page.out" <<'TEXT'
js.js shows Hello, Ada
page shows Hello, Ada
ran to its end
TEXT
    grep -q '^panic: index 3 is out of range for a length of 0 at src/page.kova:' "$scratch/page.err"
    (cd "$scratch/page" && KOVA_BROWSER=$4 "$kova" test)
    # The program's panic is told once.
    [ "$(grep -c 'index 3' "$scratch/page.err")" = 1 ]
    ;;
c)
    # Run page-calls after C has read a file. The same arguments and results as without C.
    calls=$here/../page-calls
    cp -R "$calls/kit" "$scratch/"
    cp -R "$calls/rows/js" "$calls/rows/js.js" "$scratch/with_c/"
    sed -n '/^\[deps\]/,$p' "$calls/rows/kova.toml" >> "$scratch/with_c/kova.toml"
    sed 's/^fn main()/fn rows()/' "$calls/rows/src/rows.kova" > "$scratch/with_c/src/rows.kova"
    sed -i '/c::print_first_line/a\    rows()' "$scratch/with_c/src/with_c.kova"
    # Grow the heap inside the first number call, after the arguments were read but before the result is written.
    cat >> "$scratch/with_c/first_line.c" <<'C'

#include <emscripten.h>
#include <emscripten/heap.h>
EMSCRIPTEN_KEEPALIVE int grow(void) {
    return emscripten_resize_heap(emscripten_get_heap_size() + 65536);
}
C
    sed -i 's/function number(a, b) {/function number(a, b) { if (!Module._grow()) throw Error("could not grow");/' "$scratch/with_c/js.js"
    # `run` replaces a control character (the NUL in the text row) before writing it to the terminal.
    { echo "read: a file of the page's"; sed 's/\x00/�/g' "$calls/expected.txt"; } > "$scratch/expected"
    start with_c
    for name in chrome firefox; do
        : > "$scratch/with_c.out"
        open $name
        until_it grep -q "^a dependency's: " "$scratch/with_c.out"
        cmp "$scratch/expected" "$scratch/with_c.out"
        kill "${running[-1]}"
        wait "${running[-1]}" || true
        unset 'running[-1]'
        sleep 0.5
        rm -rf "$scratch/profile"
    done
    # It ends at once after Emscripten's builds, and in the middle of one, about which it says nothing.
    for edited in no yes; do
        if [ $edited = yes ]; then
            start with_c
            sed -i 's/no such file/none/' "$scratch/with_c/first_line.c"
            get "$address" > /dev/null &
            sleep 0.3
        fi
        ended=0
        kill "${running[0]}"
        wait "${running[0]}" || ended=$?
        [ "$ended" = 143 ]
        running=()
        [ "$(wc -l < "$scratch/with_c.err")" = 1 ] || { cat "$scratch/with_c.err"; exit 1; }
    done
    ;;
esac
