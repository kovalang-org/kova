// The page of `page/` and `library/`: runs the program once for each case, and gives what it printed or how it ended.
document.body.innerHTML = `<div id="case"></div><div id="box"></div><input id="name"><input id="tick" type="checkbox">
<input id="file" type="file"><select><option>a<option>b</select><iframe></iframe><script id="script" type="module"></script>`;
const lines = [], page = document.body.innerHTML;
console.log = (line) => lines.push(line);
console.error = () => {};
for (const name of ["each", "same", "code", "frames", "form", "from js.js", "many", "at", "el.at", "selector", "create", "create script", "create base",
    "create svg", "value", "set_value", "file", "checked", "set_text script", "src script", "onclick", "srcdoc", "attribute name",
    "class", "style", "append", "insert_before", "js gives a div", "js gives null",
    "js gives text", "js takes a div"]) {
    document.body.innerHTML = page;
    document.querySelector("#case").textContent = name;
    lines.push(`== ${name}`);
    try {
        await import(`/app.js?${encodeURIComponent(name)}`);
    } catch (error) {
        // After the name of an error of the browser's, its own words.
        lines.push(error.message.replace(/( failed: \w+): [^]*/, "$1"));
    }
}
document.body.innerHTML = `<form><button id="append"></button></form>`;
lines.push("== library");
const { open, add } = await (await import("/library/app.js")).instantiate();
const view = await open("form");
await add(view, "<b>1");
lines.push(`${await add(view, "2")} ${document.body.innerHTML}`);
view.free();
const { instantiate } = await import("/rows/app.js");
for (const stream of [false, true]) {
    const { read_row } = await instantiate();
    lines.push(await read_row("li", stream));
    try {
        await read_row("button", stream);
    } catch (error) {
        lines.push(error.message.split(" at ")[0]);
    }
}
lines.push(`ran: ${globalThis.ran === true}`);
await give(lines.join("\n").replaceAll(location.host, "HOST") + "\n");
