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
