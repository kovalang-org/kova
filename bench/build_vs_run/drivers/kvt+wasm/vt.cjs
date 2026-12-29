const fs = require('node:fs')
const { Terminal } = require('./upstream/js/dist/headless.cjs')

async function main([cols, rows, path, flag]) {
    const t = new Terminal({ cols: Number(cols), rows: Number(rows), scrollback: 10_000, allowProposedApi: true })
    t.unicode.activeVersion = 'kvt' // the widths of kvt itself; the default is xterm.js's Unicode 6
    const file = fs.openSync(path)
    const buffer = new Uint8Array(65536)
    for (let n; (n = fs.readSync(file, buffer)) > 0;) {
        await new Promise((resolve) => t.write(buffer.subarray(0, n), resolve))
    }
    // Also with -q, which benchmarks time: what waited is part of the work.
    const { active } = t.buffer
    let screen = ''
    for (let y = 0; y < t.rows; y++) {
        screen += active.getLine(active.baseY + y).translateToString(true).replace(/ +$/, '') + '\n'
    }
    if (flag !== '-q') process.stdout.write(`${screen}cursor ${active.cursorY} ${active.cursorX}\n`)
}

main(process.argv.slice(2))
