// How many elements of its own the page has, with a new one.
export function mark() {
    document.body.append(document.createElement("mark"));
    return document.querySelectorAll("mark").length;
}
