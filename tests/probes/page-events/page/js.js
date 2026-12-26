/** @param {HTMLElement} el */
export function press(el) { el.click(); }

/** @param {HTMLInputElement} field */
export function type(field) {
    const fire = (value) => {
        field.value = value;
        field.dispatchEvent(new Event('input'));
    };
    // The browser may keep focus in a different window.
    field.dispatchEvent(new FocusEvent('focus'));
    fire('one');
    fire('two');
    field.click();
    fire('three');
    field.value = 'later';
    move(field);
}

/** @param {HTMLElement} field */
export function move(field) {
    field.dispatchEvent(new PointerEvent('pointermove', { button: -1, clientX: 51 }));
    field.dispatchEvent(new PointerEvent('pointermove', { button: -1, clientX: 52 }));
}

/** @param {HTMLElement} el @returns {boolean} */
export function key(el) {
    const key = (ctrlKey) => el.dispatchEvent(new KeyboardEvent('keydown', {
        key: '💡', ctrlKey, cancelable: true, bubbles: true, repeat: true, isComposing: true,
    }));
    return key(false) && !key(true);
}

export function resize() { dispatchEvent(new Event('resize')); }

/** @param {HTMLElement} el */
export function later(el) { setTimeout(() => el.click(), 0); }

/** @returns {string} */
export function scenario() { return document.title; }

/** @param {HTMLElement} el @returns {number} */
export function nested(el) {
    el.dispatchEvent(new Event('grow'));
    return 42;
}
