// The page's side of `std::browser`, whose Kova source has the numbers of these functions. It is called as the
// functions of a `js.js` are, and stands in `app.js` only if the program uses that module.
//
// What is already as asked is left alone: the browser would drop a selection, a focus or a scroll position for it, and
// a screen reader might read it again.

// if elements
// What Kova says of a function that can't do what it was asked.
class $Refusal extends $WrongResult {
    constructor(message) {
        super();
        this.message = message;
    }
}

function $document() {
    if (globalThis.document === undefined) throw new $Refusal("was called where there is no page, as in a worker or in Node");
    return document;
}

// A form has its fields as properties, by their names and ids, before its own: `form.remove` may be a button.
const $form = {
    get(form, name) {
        const own = Reflect.get(HTMLFormElement.prototype, name, form);
        return typeof own === "function" ? own.bind(form) : own;
    },
    set: (form, name, value) => Reflect.set(HTMLFormElement.prototype, name, value, form),
};

function $element($, i) {
    const el = $.object(i);
    return el instanceof HTMLFormElement ? new Proxy(el, $form) : el;
}

// What each of these holds becomes code, or decides where the page's code comes from. Nothing of Kova's text may.
const $CODE = /^(script|base|animate|set)$/i;

function $inert(el) {
    if ($CODE.test(el.localName)) throw new $Refusal(`would change a \`<${el.localName}>\`, which decides what code the page runs: a function of \`js.js\` has to do that`);
    return el;
}

// The attributes that hold an address which the page may open, whatever comes before a `:`.
const $ADDRESS = /^(.*:)?(href|src|action|formaction|data)$/i;
// As a browser reads one: it skips spaces and controls at the start, and tabs and line ends anywhere.
const $SCRIPT = new RegExp(`^[\\0- ]*${[..."javascript:"].join("[\\t\\n\\r]*")}`, "i");

function $having(el, property, type) {
    if (typeof el[property] !== type) throw new $Refusal(`was asked of a \`<${el.localName}>\`, which has no \`${property}\``);
    return el;
}

$calls[1] = [
    // The first element inside one, or in the page, that a selector matches.
    ($, i, to) => { $.give_or_null("give_object", to, ($element($, i) ?? $document()).querySelector($.text(i + 1))); },
    // create
    ($, i, to) => {
        const tag = $.text(i);
        if ($CODE.test(tag)) throw new $Refusal(`can't make a \`<${tag}>\`, which decides what code the page runs: a function of \`js.js\` has to do that`);
        if (/^(svg|math)$/i.test(tag)) throw new $Refusal(`makes elements of HTML, and \`<${tag}>\` is none: write it into the page's HTML, or make it in \`js.js\``);
        $.give_object(to, $document().createElement(tag));
    },
    // hidden
    ($, i, to) => { $.give_boolean(to, $document().visibilityState === "hidden"); },
    // stored. The browser may refuse a page its storage.
    ($, i, to) => {
        let text = null;
        try {
            text = localStorage.getItem($.text(i));
        } catch {}
        $.give_or_null("give_text", to, text);
    },
    // store
    ($, i, to) => {
        const key = $.text(i), text = $.text(i + 1);
        let done = true;
        try {
            if (text === null) localStorage.removeItem(key);
            else localStorage.setItem(key, text);
        } catch {
            done = false;
        }
        $.give_boolean(to, done);
    },
    // address
    ($, i, to) => { $.give_text(to, $document().location.href); },
    // go. The browser refuses another site's address, and Safari more than 100 in 10 seconds.
    ($, i, to) => {
        const page = $document();
        let url = null;
        try {
            url = new URL($.text(i), page.baseURI).href;
            if (url !== location.href) history.pushState(null, "", url);
        } catch {}
        $.give_boolean(to, url === location.href);
    },
    // text
    ($, i, to) => { $.give_text(to, $element($, i).textContent); },
    // set_text
    ($, i) => {
        const el = $inert($element($, i)), text = $.text(i + 1), first = el.firstChild;
        const same = first === null ? text === "" : first === el.lastChild && first.nodeType === 3 && first.data === text;
        if (!same) el.textContent = text;
    },
    // value
    ($, i, to) => { $.give_text(to, $having($element($, i), "value", "string").value); },
    // set_value
    ($, i) => {
        const el = $having($element($, i), "value", "string"), text = $.text(i + 1);
        if (el.value !== text) el.value = text;
    },
    // checked
    ($, i, to) => { $.give_boolean(to, $having($element($, i), "checked", "boolean").checked); },
    // set_checked
    ($, i) => {
        const el = $having($element($, i), "checked", "boolean"), on = $.boolean(i + 1);
        if (el.checked !== on) el.checked = on;
    },
    // attribute
    ($, i, to) => { $.give_or_null("give_text", to, $element($, i).getAttribute($.text(i + 1))); },
    // set_attribute
    ($, i) => {
        const el = $inert($element($, i)), name = $.text(i + 1);
        let value = $.text(i + 2);
        if (/^on/i.test(name)) throw new $Refusal(`can't set \`${name}\`, whose text runs as code: write the listener in \`js.js\``);
        if (/^srcdoc$/i.test(name)) throw new $Refusal(`can't set \`${name}\`, whose text becomes a page of its own: a function of \`js.js\` has to do that`);
        if ($ADDRESS.test(name) && $SCRIPT.test(value)) value = "about:blank";
        if (el.getAttribute(name) !== value) el.setAttribute(name, value);
    },
    // remove_attribute
    ($, i) => { $inert($element($, i)).removeAttribute($.text(i + 1)); },
    // set_class
    ($, i) => { $element($, i).classList.toggle($.text(i + 1), $.boolean(i + 2)); },
    // set_style
    ($, i) => {
        const el = $element($, i), property = $.text(i + 1);
        // The browser would ignore it and say nothing.
        if (/^(?!--).*[A-Z]/.test(property)) throw new $Refusal(`doesn't know \`${property}\`: write it as CSS does, \`${property.replace(/[A-Z]/g, "-$&").toLowerCase()}\``);
        el.style.setProperty(property, $.text(i + 2));
    },
    // append
    ($, i) => {
        const el = $element($, i), child = $.object(i + 1);
        if (el.lastChild !== child) el.append(child);
    },
    // insert_before
    ($, i) => {
        const child = $.object(i + 1), before = $.object(i + 2);
        const there = $element($, i + 2).parentNode === $.object(i) && (child === before || $element($, i + 1).nextSibling === before);
        if (!there) $element($, i).insertBefore(child, before);
    },
    // focus
    ($, i) => { $element($, i).focus(); },
    // scroll_into_view
    ($, i) => { $element($, i).scrollIntoView({ block: "nearest", inline: "nearest" }); },
    // clear
    ($, i) => { $element($, i).replaceChildren(); },
    // remove
    ($, i) => { $element($, i).remove(); },
];

// Elements that a `js.js` takes and gives. `kind` is the class that its JSDoc names.

function $is_element(value, kind) {
    // One of a frame's page is of that page's own classes.
    const Kind = (value?.ownerDocument?.defaultView ?? globalThis)[kind];
    return typeof Kind === "function" && value instanceof Kind;
}

$page.prototype.element = function (i, kind) {
    const el = this.object(i);
    if (el !== null && !$is_element(el, kind)) throw new $Refusal(`was given a \`<${el.localName}>\`, and its JSDoc says \`${kind}\``);
    return el;
};

$page.prototype.give_element = function (to, value, kind) {
    if (!$is_element(value, kind)) {
        throw $is_element(value, "Element") ? new $Refusal(`gave a \`<${value.localName}>\`, and its JSDoc says \`${kind}\``)
            : new $WrongResult(value, `\`${kind}\``);
    }
    this.give_object(to, value);
};
// else
$calls[1] = [];
// end
// if fetch
// Fetch owns the connection until the body ends. A reader that stops early aborts it too.
class $body extends $stream {
    #controller;

    constructor(page, reader, controller) {
        super(page, (to, bytes) => {
            // A service worker can give the entire file as one chunk. Keep the rest here,
            // not in the module's memory before a small read can even check its limit.
            const size = 65536;
            if (bytes.length > size) {
                this.values.unshift(bytes.subarray(size));
                bytes = bytes.subarray(0, size);
            }
            page.keep(to, bytes, 0);
        }, reader, 1);
        this.#controller = controller;
    }

    cancel() {
        if (!this.ended) this.#controller.abort();
        super.cancel();
    }
}

$calls[1][64] = ($, i, to) => {
    const controller = new AbortController();
    const headers = new Headers(), fields = $.texts(i + 2);
    try {
        for (let k = 0; k < fields.length; k += 2) {
            // Headers would silently trim a line ending at either end.
            if (/[\0-\x08\x0a-\x1f\x7f]/.test(fields[k + 1])) throw new TypeError();
            headers.append(fields[k], fields[k + 1]);
        }
    } catch {
        throw new DOMException("invalid request header", "BadHeader");
    }
    const result = fetch(new URL($.text(i), location.href), {
        method: $.text(i + 1), headers, body: $.array(Uint8Array, i + 3),
        credentials: $.boolean(i + 4) ? "same-origin" : "omit", signal: controller.signal,
    });
    $.give_promise(to, result, (at, response) => {
        // The two words of a result: the size of the packed texts, then the stream and status.
        $.give_texts(at, [response.url, ...Array.from(response.headers).flat()]);
        $.words[2 * at + 2] = response.body ? $.hold(new $body($, response.body.getReader(), controller)) : 0;
        $.words[2 * at + 3] = response.status;
    }, false, controller);
};
// end
// if events

// A queue has one reader, any number of senders and one or more views. A listener belongs to a
// view, not to the document: a detached view may be put back, and a discarded one ends now.
const $motion = new Set(["pointermove", "mousemove", "scroll", "resize", "input"]);
const $limit = 1000;

class $queue {
    hits = [];
    lost = false;
    reader;
    senders = new Set();
    frame;
    // The tasks that have read, by number.
    readers = new Set();

    push(binding, event) {
        if (binding.replace && this.hits.at(-1)?.binding === binding) {
            this.hits.at(-1).event = event;
        } else if (event && this.hits.length >= $limit) {
            // Only the page's user is without a bound. The program asked for each timer and frame.
            this.lost = true;
        } else {
            this.hits.push({ binding, event });
            this.reader?.wake();
        }
    }

    // Whether the running task may send. One that reads must never wait for room, which only it
    // makes: the page's user could fill the queue and so stop the program for ever. Before the
    // first read nobody knows who will.
    room(task) {
        return this.hits.length < $limit || this.readers.size === 0 || this.readers.has(task);
    }

    space() {
        for (const sender of this.senders) {
            sender.wake();
            break;
        }
    }
}

// The same protocol as a stream's `next`. A dispatch inside a call, as `focus`, must not enter
// the scheduler. Read the address only on the later turn: the task may have stopped by then.
class $wait {
    constructor(page, queue, read) {
        this.page = page;
        this.queue = queue;
        this.read = read;
        if (read && queue.reader) throw new $Refusal("has two readers: call `next` in one loop and `send` from other tasks");
        this.task = page.running();
        if (read) {
            queue.reader = this;
            queue.readers.add(this.task);
        }
    }

    next(to, place) {
        const q = this.queue;
        if (this.read ? q.hits.length : q.room(this.task)) {
            this.leave();
            return false;
        }
        if (!this.read) q.senders.add(this);
        this.place = place;
        this.page.words[2 * to + 2] = 2;
        return true;
    }

    leave() {
        this.place = 0;
        const q = this.queue;
        if (this.read) q.reader = undefined;
        else if (q.senders.delete(this) && q.hits.length < $limit) q.space();
    }

    wake() {
        if (this.asked) return;
        this.asked = true;
        queueMicrotask(() => {
            this.asked = false;
            if (this.place) this.page.tasks.came(this.place);
        });
    }
}

class $view {
    records = new Set();
    // if development
    look = 1000;
    // end

    constructor(page, queue = new $queue()) {
        this.page = page;
        this.queue = queue;
        page.views.add(this);
    }

    listen(target, name, message, test, instead, stop) {
        const binding = { view: this, message, test, replace: $motion.has(name) };
        const hear = (e) => {
            const page = this.page;
            if (page.eventError) return;
            const event = $snapshot(e);
            if (test) {
                try {
                    if (!page.filter(test, page.hold(event))) return;
                } catch (error) {
                    // Dispatch reports and swallows an exception. End the program instead, including
                    // the call that fired the event if it was one of ours.
                    page.eventError = error;
                    page.tasks.stop(error);
                    return;
                }
            }
            if (instead) e.preventDefault();
            if (stop) e.stopPropagation();
            this.queue.push(binding, event);
        };
        EventTarget.prototype.addEventListener.call(target, name, hear, { passive: false });
        binding.end = () => EventTarget.prototype.removeEventListener.call(target, name, hear);
        this.records.add(binding);
        // if development
        binding.target = target;
        if (this.records.size >= this.look) {
            this.look *= 2;
            // Once the program waits: rows are often given listeners before they are put in the page.
            queueMicrotask(() => {
                const gone = [...this.records].filter(({ target }) => target?.isConnected === false).length;
                if (gone >= 500) console.warn(`browser::Events: ${gone} listeners are on elements that are no longer in the page, and stay as long as the \`Events\` they were made on. For rows or views that are made again, register on \`let rows = events.view()\`, kept with them: dropping it ends its listeners.`);
            });
        }
        // end
    }

    send(message, when, ns) {
        const q = this.queue;
        if (when === 2 && q.frame) return false;
        const binding = { view: this, message };
        this.records.add(binding);
        const give = () => {
            binding.end = undefined;
            q.push(binding);
        };
        if (when === 2) {
            q.frame = binding;
            const id = requestAnimationFrame(give);
            binding.end = () => cancelAnimationFrame(id);
        } else if (when === 1) {
            const until = performance.now() + Number(ns) / 1e6;
            const schedule = () => {
                const left = until - performance.now();
                const id = setTimeout(() => performance.now() < until ? schedule() : give(), Math.min(Math.ceil(left), 2147483647));
                binding.end = () => clearTimeout(id);
            };
            schedule();
        } else give();
        return true;
    }

    end() {
        if (!this.page.views.delete(this)) return;
        const q = this.queue;
        for (const binding of this.records) binding.end?.();
        if (q.frame?.view === this) q.frame = undefined;
        const before = q.hits.length;
        if (before) q.hits = q.hits.filter(hit => hit.binding.view !== this);
        if (q.hits.length < before) q.space();
    }
}

// Forms can have controls called `value` and `checked`. A pointer move has button -1. A
// synthetic event need not even be of the kind its name suggests. Take only fields of the right type.
// Safari sends the Enter that ends a composition after it, with the key code 229 alone to tell.
function $snapshot(e) {
    const target = e.target;
    const value = target?.value;
    const button = e.button;
    const flags = (Number.isInteger(button) && button >= 0 && button <= 255 ? button : 0)
        | (target?.checked === true ? 256 : 0) | (e.repeat ? 512 : 0) | (e.isComposing || e.keyCode === 229 ? 1024 : 0)
        | (e.ctrlKey ? 2048 : 0) | (e.shiftKey ? 4096 : 0) | (e.altKey ? 8192 : 0) | (e.metaKey ? 16384 : 0);
    const ms = e.timeStamp;
    return {
        key: typeof e.key === "string" ? e.key : "", value: typeof value === "string" ? value : "",
        x: Number.isFinite(e.clientX) ? e.clientX : 0, y: Number.isFinite(e.clientY) ? e.clientY : 0,
        flags, at: ms >= 0 && ms < 9e12 ? BigInt(Math.round(ms * 1e6)) : 0n,
    };
}

// Addresses of messages and tests are unsigned words. Only Kova reads or frees either.
const $events = [
    ($, i, to) => $.give_object(to, new $view($, $.object(i)?.queue)),
    ($, i, to) => {
        const view = $.object(i);
        view.end();
        const binding = view.records.values().next().value;
        if (binding) {
            view.records.delete(binding);
            $.words[2 * to] = binding.message;
            $.words[2 * to + 2] = binding.test ?? 0;
        }
    },
    ($, i) => {
        const name = $.text(i + 2);
        const target = $.object(i + 1) ?? (name === "visibilitychange" ? $document() : window);
        $.object(i).listen(target, name, $.words[2 * i + 6], $.words[2 * i + 8], $.boolean(i + 5), $.boolean(i + 6));
    },
    ($, i, to) => $.give_object(to, new $wait($, $.object(i).queue, $.boolean(i + 1))),
    ($, i, to) => {
        const message = $.words[2 * i + 2];
        $.words[2 * to] = $.object(i).send(message, $.words[2 * i + 4], $.longs[i + 3]) ? 0 : message;
    },
    ($, i, to) => {
        const q = $.object(i).queue;
        const { binding, event } = q.hits.shift();
        if (!event) binding.view.records.delete(binding);
        if (binding === q.frame) q.frame = undefined;
        $.words[2 * to] = binding.message;
        $.words[2 * to + 2] = q.lost ? 1 : 0;
        $.words[2 * to + 3] = event ? $.hold(event) : 0;
        q.lost = false;
        q.space();
    },
    ($, i, to) => {
        const e = $.object(i);
        $.floats[to] = e.x;
        $.floats[to + 1] = e.y;
    },
    ($, i, to) => {
        const e = $.object(i);
        $.words[2 * to] = e.flags;
        $.longs[to + 1] = e.at;
    },
    ($, i, to) => {
        const e = $.object(i);
        $.give_texts(to, [e.key, e.value]);
    },
];
$events.forEach((call, i) => { $calls[1][32 + i] = call; });
// end
