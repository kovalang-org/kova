// The package's own build: Kova to WebAssembly, wasm-opt, then a bundle. After it, the command that is measured.
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

execFileSync(process.execPath, ['upstream/js/tools/build.mjs'], { stdio: 'inherit' })
fs.writeFileSync('vt', `#!${process.execPath}\n${fs.readFileSync('vt.cjs', 'utf8')}`, { mode: 0o755 })
