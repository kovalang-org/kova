// JavaScript for a program with C, whose page Emscripten makes (`emcc --js-library`): how it waits
// (`os/browser/tasks.h`, `os/browser/emscripten.h`), and how the program ends. Only a program that can wait gets the
// first, which is `tasks.mjs` as other programs have it.
addToLibrary({
    // Emscripten's preprocessor would take the names of private fields for its own words, so it isn't shown the file.
    $kovaTasks: "=new (class" + process.getBuiltinModule("node:fs")
        .readFileSync(JS_LIBRARIES.find((path) => /[\\/]os[\\/]browser[\\/]emscripten\.js$/.test(path)).replace(/emscripten\.js$/, "tasks.mjs"), "utf8")
        // No exports for JavaScript or calls of js.js beside C. These sections in tasks.mjs never nest.
        .replace(/^[ \t]*\/\/ if (?:tasks|waits)\n[\s\S]*?\/\/ end\n/gm, "")
        .split("export class Tasks")[1] + ")",

    kova_js_suspend__deps: ["$kovaTasks", "$kovaCallMain", "$getWasmTableEntry"],
    kova_js_suspend: `=(() => {
        const { suspend } = kovaTasks.imports;
        const wait = (stack, next, task, turn) => {
            kovaTasks.use({ kova_page_task: getWasmTableEntry(task), kova_page_turn: getWasmTableEntry(turn) });
            return kovaTasks.suspend(stack, next);
        };
        return WebAssembly.Suspending ? new WebAssembly.Suspending(wait) : suspend;
    })()`,
    kova_js_turn__deps: ["$kovaTasks"],
    kova_js_turn: () => kovaTasks.imports.turn(),
    kova_js_timer__deps: ["$kovaTasks"],
    kova_js_timer: (ms) => kovaTasks.imports.timer(ms),
    kova_js_frame__deps: ["$kovaTasks"],
    kova_js_frame: () => kovaTasks.imports.frame(),

    // No task goes on, `main` neither.
    $kovaStop: () => {
        if (typeof kovaTasks != "undefined") kovaTasks.stop("unwind");
    },

    // Emscripten's own call of `main`, but one whose result is a promise, as a suspended call's has to be.
    $kovaCallMain__deps: ["$stackAlloc", "$stringToUTF8OnStack", "$exitJS", "$handleException", "$runtimeKeepalivePush", "$runtimeKeepalivePop", "$kovaStop"],
    $kovaCallMain__postset: "callMain = kovaCallMain;",
    $kovaCallMain: (args = []) => {
        const words = [thisProgram, ...args];
        const argv = stackAlloc((words.length + 1) * 4);
        words.forEach((word, i) => { HEAPU32[(argv >> 2) + i] = stringToUTF8OnStack(word); });
        HEAPU32[(argv >> 2) + words.length] = 0;
        const main = wasmExports["main"];
        const enter = WebAssembly.promising ? WebAssembly.promising(main) : async (...given) => main(...given);
        // Else the end of the first call by the page while `main` waits ends the program.
        runtimeKeepalivePush();
        return enter(words.length, argv).then((status) => {
            runtimeKeepalivePop();
            exitJS(status, true);
        }).catch((error) => {
            kovaStop();
            handleException(error);
        });
    },

    // Emscripten's own only stops the page's call that it is in, if the program waits meanwhile.
    exit__deps: ["_emscripten_runtime_keepalive_clear", "$exitJS", "$kovaStop"],
    exit: (status) => { kovaStop(); __emscripten_runtime_keepalive_clear(); exitJS(status); },

    // A panic's message, for a test that expects one: in node, to the file `path`; a page has it from `Module`.
    kova_js_note__deps: ["$UTF8ToString"],
    kova_js_note: (path, text) => {
        if (ENVIRONMENT_IS_NODE) require("node:fs").writeFileSync(UTF8ToString(path), UTF8ToString(text));
        else Module["onPanic"]?.(UTF8ToString(text));
    },

    // After a panic's message: a trap alone ends only the call it is in, and loses the line that was printed so
    // far. `main`'s own call, or a task's, tells of it by its promise; one by the page doesn't.
#if SYSCALLS_REQUIRE_FILESYSTEM
    kova_js_end__deps: ["$FS", "$kovaStop"],
    kova_js_end: (by_page) => {
        ABORT = true;
        if (by_page) kovaStop();
        for (const fd of [1, 2]) {
            const tty = FS.streams[fd]?.tty;
            tty?.ops.fsync(tty);
        }
    },
#else
    kova_js_end__deps: ["$flush_NO_FILESYSTEM", "$kovaStop"],
    kova_js_end: (by_page) => {
        ABORT = true;
        if (by_page) kovaStop();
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
