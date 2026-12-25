// JavaScript for a program with C, whose page Emscripten makes (`emcc --js-library`): how C waits
// (`os/browser/emscripten.h`), and how the program ends. Only a program that can wait gets the first.
addToLibrary({
    // Gives the thread back to the page, and goes on at the next frame, or after `ms` if that isn't 0. The
    // engine suspends all of the program's calls meanwhile (JSPI), so `main` must be entered as below.
    kova_js_park__deps: ["$kovaCallMain", "$runtimeKeepalivePush", "$runtimeKeepalivePop"],
    kova_js_park: `(() => {
        const time = (ms) => new Promise((resolve) => {
            if (ms === 0 && globalThis.requestAnimationFrame) requestAnimationFrame(() => resolve());
            else if (ms === 0) setTimeout(resolve);
            else {
                // A timer may be early, and Kova and C take it that it isn't.
                const until = performance.now() + ms;
                const again = () => {
                    const left = until - performance.now();
                    // A longer timer than 2^31 ms ends at once.
                    if (left > 0) setTimeout(again, Math.min(Math.ceil(left), 1e9)); else resolve();
                };
                again();
            }
        });
        // Else the end of the first call by the page meanwhile, with \`main\` off the stack, ends the program.
        const wait = (ms) => {
            runtimeKeepalivePush();
            return time(ms).then(() => {
                // One that ended meanwhile, in the page's call, doesn't go on.
                if (ABORT) return new Promise(() => {});
                runtimeKeepalivePop();
            });
        };
        if (WebAssembly.Suspending) return new WebAssembly.Suspending(wait);
        return () => { throw new Error("this program waits, which needs WebAssembly's JavaScript Promise Integration: a browser from Chrome 137, Firefox 153 or Safari 27 on has it"); };
    })()`,

    // Emscripten's own call of `main`, but one whose result is a promise, as a suspended call's has to be.
    $kovaCallMain__deps: ["$stackAlloc", "$stringToUTF8OnStack", "$exitJS", "$handleException"],
    $kovaCallMain__postset: "callMain = kovaCallMain;",
    $kovaCallMain: (args = []) => {
        const words = [thisProgram, ...args];
        const argv = stackAlloc((words.length + 1) * 4);
        words.forEach((word, i) => { HEAPU32[(argv >> 2) + i] = stringToUTF8OnStack(word); });
        HEAPU32[(argv >> 2) + words.length] = 0;
        const main = wasmExports["main"];
        const enter = WebAssembly.promising ? WebAssembly.promising(main) : async (...given) => main(...given);
        return enter(words.length, argv).then((status) => exitJS(status, true)).catch(handleException);
    },

    // Emscripten's own only stops the page's call that it is in, if the program waits meanwhile.
    exit__deps: ["_emscripten_runtime_keepalive_clear", "$exitJS"],
    exit: (status) => { __emscripten_runtime_keepalive_clear(); exitJS(status); },

    // A panic's message, for a test that expects one: in node, to the file `path`.
    kova_js_note__deps: ["$UTF8ToString"],
    kova_js_note: (path, text) => { require("node:fs").writeFileSync(UTF8ToString(path), UTF8ToString(text)); },

    // After a panic's message: a trap alone ends only the call it is in, and loses the line that was printed so
    // far.
#if SYSCALLS_REQUIRE_FILESYSTEM
    kova_js_end__deps: ["$FS"],
    kova_js_end: () => {
        ABORT = true;
        for (const fd of [1, 2]) {
            const tty = FS.streams[fd]?.tty;
            tty?.ops.fsync(tty);
        }
    },
#else
    kova_js_end__deps: ["$flush_NO_FILESYSTEM"],
    kova_js_end: () => {
        ABORT = true;
        flush_NO_FILESYSTEM();
    },
#endif

    // Emscripten's own functions that suspend C would do so without Kova's knowledge.
    ...Object.fromEntries(["emscripten_wget", "emscripten_wget_data", "emscripten_scan_registers",
        "emscripten_fiber_swap", "emscripten_idb_load", "emscripten_idb_store", "emscripten_idb_delete",
        "emscripten_idb_exists", "emscripten_idb_clear", "emscripten_idb_load_blob", "emscripten_idb_store_blob",
        "emscripten_idb_free_blob", "emscripten_idb_read_from_blob", "emscripten_promise_await",
        "emscripten_lazy_load_code", "_load_secondary_module", "_emval_await",
    ].flatMap((name) => [
        // With as many parameters as any of them, which Emscripten compares with the C function's.
        [name, (a, b, c, d, e, f) => {}],
        [name + "__deps", [() => error(`\`${name}\` suspends C, which a Kova program doesn't support: in a page C waits by \`emscripten_sleep\` or \`nanosleep\`, and by what calls them`)]],
    ])),
});
