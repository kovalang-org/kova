document.body.innerHTML = '<input><button type="button">test</button>';
const button = document.querySelector('button');
console.error = () => {};
let warned = '';
console.warn = (text) => { warned += text; };
const development = (await (await fetch('/app.js')).text()).includes('trace(');
// Only the two scripted resizes belong to this sequence, not a window opening or changing size.
window.addEventListener('resize', e => { if (e.isTrusted) e.stopImmediatePropagation(); }, true);
// A background page may get no frames. Give each frame a cancellable turn instead.
window.requestAnimationFrame = window.setTimeout;
window.cancelAnimationFrame = window.clearTimeout;
// Keep the actual listener identities, so a leaked one can't be hidden by a guard in its body.
const listeners = new Set();
const { addEventListener: add, removeEventListener: remove } = EventTarget.prototype;
EventTarget.prototype.addEventListener = function (type, f, options) {
    if (this === button || this === window && type === 'resize') listeners.add(f);
    return add.call(this, type, f, options);
};
EventTarget.prototype.removeEventListener = function (type, f, options) {
    listeners.delete(f);
    return remove.call(this, type, f, options);
};
const pending = new Set();
for (const [start, cancel] of [['setTimeout', 'clearTimeout'], ['requestAnimationFrame', 'cancelAnimationFrame']]) {
    const schedule = window[start], stop = window[cancel];
    window[start] = (f, ...args) => {
        const id = schedule((...values) => {
            pending.delete(start + id);
            f(...values);
        }, ...args);
        pending.add(start + id);
        return id;
    };
    window[cancel] = (id) => {
        pending.delete(start + id);
        stop(id);
    };
}
for (const [name, wanted] of [['loop', ''], ['two', 'two readers'], ['panic', 'end now'],
                              ['only', 'bad test'], ['inside', 'bad test'], ['rows', '']]) {
    document.title = name;
    let message = '';
    try { await import(`/app.js?${name}`); } catch (error) { message = error.message; }
    if (wanted ? !message.includes(wanted) : message) throw new Error(`${name}: got ${message}, wanted ${wanted}`);
    if (pending.size) throw new Error(`${name}: still pending: ${[...pending]}`);
    if (listeners.size) throw new Error(`${name}: ${listeners.size} listeners left`);
}
if (warned.includes('events.view()') !== development) throw new Error(`rows: warned ${warned}`);
await give('ok');
