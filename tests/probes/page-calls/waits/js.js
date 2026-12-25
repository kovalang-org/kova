let turns = 0;
const timer = setInterval(() => { turns++; }, 1);

/** @param {string} text @returns {string[]} */
export function parts(text) { return text.split(","); }
/** @returns {boolean} whether the page had its turn meanwhile */
export function ran() { clearInterval(timer); return turns > 0; }
/** @returns {string} */
export function mode() { return process.argv[2]; }
export function fail() { clearInterval(timer); throw new RangeError("from a task"); }
/** @param {string} text */
export function show(text) { console.log(text); }
