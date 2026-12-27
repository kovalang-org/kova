// JavaScript for a program with C, whose page Emscripten makes (`emcc --js-library`): how it waits
// (`os/browser/tasks.h`, `os/browser/emscripten.h`), and how the program ends. Only a program that can wait gets the
// first, which is `tasks.mjs` as other programs have it.
#if MODULARIZE || EXPORT_NAME != 'Module'
error("app.js starts Emscripten through the global Module: leave -sMODULARIZE and -sEXPORT_NAME out of EMCC_CFLAGS");
#endif
#if USE_CLOSURE_COMPILER
error("Closure cannot compile the page's private fields: leave --closure out of EMCC_CFLAGS");
#endif
// Only a program that actually waits for JavaScript imports kova_js_listen.
const kovaWaits = DEFAULT_LIBRARY_FUNCS_TO_INCLUDE.includes("kova_js_listen");
addToLibrary({
    // js.js can call back into C and grow memory before it returns. Read Emscripten's current views.
    $kovaHeap: `=({ get floats() { return HEAPF64; }, get longs() { return HEAP64; },
                   get words() { return HEAPU32; }, get bytes() { return HEAPU8; } })`,
    kova_js_call__deps: ["$kovaHeap"],
    kova_js_call: (at, given, list, number) => Module["kovaPage"].call(kovaHeap, at, given, list, number),
    kova_js_filter__deps: ["$kovaTasks", "$getWasmTableEntry"],
    kova_js_filter: (filter, running) => {
        const page = Module["kovaPage"];
        page.filter = getWasmTableEntry(filter);
        page.running = getWasmTableEntry(running);
        page.tasks = kovaTasks;
    },
    kova_js_listen__deps: ["$kovaTasks", "$getWasmTableEntry"],
    kova_js_listen: (came) => {
        kovaTasks.wake = getWasmTableEntry(came);
        Module["kovaPage"].tasks = kovaTasks;
    },

#if DEFAULT_LIBRARY_FUNCS_TO_INCLUDE.includes("kova_js_suspend")
    // Emscripten's preprocessor would take the names of private fields for its own words, so it isn't shown the file.
    $kovaTasks: "=new (class" + process.getBuiltinModule("node:fs")
        .readFileSync(JS_LIBRARIES.find((path) => /[\\/]os[\\/]browser[\\/]emscripten\.js$/.test(path)).replace(/emscripten\.js$/, "tasks.mjs"), "utf8")
        // No exports for JavaScript beside C. These sections in tasks.mjs never nest.
        .replace(/^[ \t]*\/\/ if (tasks|waits)\n([\s\S]*?)\/\/ end\n/gm,
            (_, kind, body) => kind === "waits" && kovaWaits ? body : "")
        .split("export class Tasks")[1] + ")",
#else
    // Notifications can keep the turn import alive, and an event filter can call stop on a panic.
    // Without a stack switch (what keeps kova_page_task without C), neither has a task to run or stop.
    $kovaTasks: "=({ imports: { turn() {} }, stop() {} })",
#endif

    // As for Emscripten fibers: both the C stack API and the checks on writes to __stack_pointer
    // need the new limits *before* the switch. Reserve the first 16 bytes for Kova's own mark.
    kova_js_limits__deps: ["$kovaTasks", "$stackSave", "emscripten_stack_set_limits", "emscripten_stack_init"],
    kova_js_limits: (top, fresh) => {
        if (top) {
            kovaTasks.base = stackSave();
            _emscripten_stack_set_limits(top, HEAPU32[top >>> 2] + 16);
        } else {
            kovaTasks.base = 0;
            _emscripten_stack_init();
        }
#if STACK_OVERFLOW_CHECK >= 2
        setStackLimits();
#endif
#if STACK_OVERFLOW_CHECK
        if (fresh) writeStackCookie();
#endif
    },

    kova_js_suspend__deps: ["$kovaTasks", "$kovaCallMain", "$getWasmTableEntry"],
    kova_js_suspend: `=(() => {
        const { suspend } = kovaTasks.imports;
        const wait = (stack, next, task, turn) => {
            kovaTasks.use({ kova_page_task: getWasmTableEntry(task), kova_page_turn: getWasmTableEntry(turn)${kovaWaits ? ", kova_page_came: place => kovaTasks.wake(place)" : ""} });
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
#if DEFAULT_LIBRARY_FUNCS_TO_INCLUDE.includes("kova_js_limits")
    $kovaStop__deps: ["$stackRestore", "kova_js_limits"],
#endif
    $kovaStop: () => {
#if DEFAULT_LIBRARY_FUNCS_TO_INCLUDE.includes("kova_js_limits")
        // A trap or a host exception bypasses the return from kova_page_run.
        const base = kovaTasks.base;
        if (base) {
            _kova_js_limits(0, 0);
            stackRestore(base);
        }
#endif
        if (typeof kovaTasks != "undefined") kovaTasks.stop("unwind");
#if DEFAULT_LIBRARY_FUNCS_TO_INCLUDE.includes("kova_js_call")
        // A program can open a stream and panic before ever waiting for it.
        Module["kovaPage"].end?.();
#endif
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
    kova_js_note: (path, text, count) => {
        const bytes = HEAPU8.subarray(text >>> 0, (text >>> 0) + (count >>> 0));
        if (ENVIRONMENT_IS_NODE) require("node:fs").writeFileSync(UTF8ToString(path), bytes);
        else Module["onPanic"]?.(new TextDecoder("utf-8", { ignoreBOM: true }).decode(bytes));
    },

    // After a panic's message: a trap alone ends only the call it is in, and loses the line printed so far.
#if SYSCALLS_REQUIRE_FILESYSTEM
    kova_js_end__deps: ["$FS", "$kovaStop"],
#else
    kova_js_end__deps: ["$flush_NO_FILESYSTEM", "$kovaStop"],
#endif
    kova_js_end: (by_page) => {
        ABORT = true;
        // Only a call through kovaCallMain or one of its tasks reports the panic by promise.
        if (by_page || typeof kovaCallMain == "undefined") kovaStop();
#if SYSCALLS_REQUIRE_FILESYSTEM
        for (const fd of [1, 2]) {
            const tty = FS.streams[fd]?.tty;
            tty?.ops.fsync(tty);
        }
#else
        flush_NO_FILESYSTEM();
#endif
    },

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
