// What follows is the same for every program with C. `app.c.js` is Emscripten's script, with the module in it.

// if files
// The files of the page, for the C library, which can't wait for one: they are all there before the program starts, below
// `web/` as in the package's folder.
const $contents = await Promise.all($files.map(async (name) => {
    const file = new URL(name.split("/").map(encodeURIComponent).join("/"), import.meta.url);
    const response = await fetch(file);
    if (!response.ok) throw new Error(`${file} can't be loaded: status ${response.status}`);
    return new Uint8Array(await response.arrayBuffer());
}));

function $write_files() {
    // A program that opens no file has none of Emscripten's file system.
    if (typeof FS === "undefined") return;
    for (const [i, name] of $files.entries()) {
        const path = `/web/${name}`;
        FS.mkdirTree(path.slice(0, path.lastIndexOf("/")));
        FS.writeFile(path, $contents[i]);
        $contents[i] = null;
    }
}
// end

await new Promise((ended, failed) => {
    globalThis.Module = {
        // if calls
        kovaPage: new $page(),
        // end
        // Where C libraries draw.
        canvas: document.querySelector("canvas"),
        // if files
        preRun: [$write_files],
        // end
        // if test
        // Time the test, not loading the module. The last argument has it tell `onPanic`.
        noInitialRun: true,
        async onRuntimeInitialized() {
            await test.open();
            this.callMain([...test.words.slice(1), "panic"]);
        },
        print: console.log,
        printErr: console.error,
        // Dispatch can catch the trap that follows a panic in an event filter.
        onPanic: (message) => { test.panicked = message; ended(); },
        onExit: (status) => { test.status = status; ended(); },
        // end
    };
    // if test
    const trapped = (error) => {
        // Emscripten ends what called `exit` by throwing this.
        if (error?.name !== "ExitStatus") ended();
    };
    addEventListener("error", (event) => trapped(event.error));
    addEventListener("unhandledrejection", (event) => trapped(event.reason));
    // end
    const script = document.createElement("script");
    script.src = new URL("./app.c.js", import.meta.url);
    // if program
    script.onload = ended;
    // end
    script.onerror = () => failed(new Error(`${script.src} can't be loaded`));
    document.head.append(script);
});
