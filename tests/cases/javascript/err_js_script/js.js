import { a } from "./other.js";
import "../out.js";
import { b } from "./js/b.js";
import c from "a-library";
export { d } from "./js/../../d.js";

/** @returns {number} */
export function one() { return a + b + c; }
