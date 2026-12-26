// What a page writes to its console, for `kova test` and `kova run`, which show it in the terminal.

export function shown(value) {
    if (typeof value === "string") return value;
    if (value instanceof Error) {
        // Where files are is of this run alone.
        const stack = (value.stack ?? "").replaceAll(new URL(".", location).href, "").trimEnd();
        return stack.startsWith(`${value}`) ? stack : `${value}\n${stack}`;
    }
    try {
        return JSON.stringify(value) ?? String(value);
    } catch {
        return String(value);
    }
}

// Gives `write` each call from now on, as a stream's number, 0 for output and 1 for errors, and the text.
export function listen(write) {
    for (const [stream, names] of [["log", "info", "debug"], ["error", "warn"]].entries()) {
        for (const name of names) {
            const before = console[name];
            console[name] = (...values) => write(stream, values.map(shown).join(" "), () => before.apply(console, values));
        }
    }
}

// Gives `caught` each error that nobody caught, but for one that ends a program which has shown its panic, or has
// called `exit`.
export function listen_uncaught(caught) {
    const uncaught = (error) => { if (error?.name !== "Panic" && error?.name !== "ExitStatus") caught(error); };
    addEventListener("error", (event) => uncaught(event.error ?? event.message));
    addEventListener("unhandledrejection", (event) => uncaught(event.reason));
}
