// Runs the program in each of its ways, in a page or in node, and gives what it said and how it ended.

export async function check(directory, modes) {
    const lines = [];
    // A panic also goes to the console, with a trace that each browser writes otherwise.
    const error = console.error;
    console.error = () => {};
    const js = await import(`${directory}/js/page_promises/js.js`);
    for (const mode of modes) {
        globalThis.mode = mode;
        globalThis.said = [];
        lines.push(`── ${mode}`);
        let ended = "ended";
        try {
            // Another address is another program.
            await import(`${directory}/app.js?${encodeURIComponent(mode)}`);
        } catch (thrown) {
            ended = `${thrown.name}: ${thrown.message.split("\n")[0]}`;
        }
        lines.push(...globalThis.said, ended);
        // What a panic leaves behind is stopped.
        if (mode === "panic") lines.push(`aborted: ${js.aborts()}`, `cancelled: ${js.cancels()}`);
    }
    console.error = error;
    return `${lines.join("\n")}\n`;
}

export const MODES = ["waits", "panic", "wrong value", "no promise", "five", "null", "locked", "none"];
