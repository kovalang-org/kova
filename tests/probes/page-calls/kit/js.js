import { name } from "./js/deep/name.js";

/** @returns {string} */
export function first() { return name(import.meta.url); }
