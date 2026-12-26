import { greet } from "./js/greet.js";

/** @param {string} name */
export function show(name) {
    document.getElementById("out").textContent = greet(name);
    console.log("js.js shows", greet(name));
}
