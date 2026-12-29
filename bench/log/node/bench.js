const fs = require('node:fs')
const pino = require('pino')
// Node switches pipes to nonblocking mode. Restore blocking writes so a full
// pipe waits for the reader instead of triggering the sink's EAGAIN sleeps.
if (fs.fstatSync(2).isFIFO()) process.stderr._handle.setBlocking(true)
const log = pino({
  base: null,
  timestamp: pino.stdTimeFunctions.isoTime,
  formatters: { level: level => ({level}) },
}, pino.destination({dest: 2, sync: true}))
const [, , lane, row, count, warm] = process.argv
function run(n) {
  for (let id = 0; id < n; id++) {
    const fields = {path: '/items', id, ms: id + 0.25}
    if (row === 'skip') log.debug(fields, 'served')
    else log.info(fields, 'served')
  }
}
function mark() {
  fs.writeSync(1, '.')
  fs.readSync(0, Buffer.alloc(1))
}
if (warm) { run(Number(warm)); mark() }
run(Number(count))
if (warm) mark()
