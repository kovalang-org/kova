/** @param {HTMLElement} row @returns {Promise<HTMLLIElement>} */
export async function later(row) {
    await Promise.resolve();
    return row;
}

/** @param {HTMLElement} row @returns {ReadableStream<HTMLLIElement>} */
export function rows(row) {
    return new ReadableStream({
        start(out) {
            out.enqueue(row);
            out.close();
        },
    });
}
