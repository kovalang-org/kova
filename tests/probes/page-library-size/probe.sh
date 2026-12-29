#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# Two byte scans need the heap, but neither workers nor a stack switch.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
"$1" build --release --target=browser-wasm --out-dir="$3/out" "$here"
cd "$3/out"
node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { gzipSync } from 'node:zlib';
import { instantiate } from './app.js';

const bytes = readFileSync('app.wasm');
const imports = WebAssembly.Module.imports(new WebAssembly.Module(bytes));
assert(!imports.some(i => i.module === 'kova' && i.name === 'suspend'));
const size = gzipSync(bytes).length;
assert(size <= 3000, `two byte scans take ${size} bytes gzip; check for native workers`);
const scan = await instantiate();
const input = new Uint8Array(1 << 22).fill(10);
assert.equal(scan.lines(input), input.length);
assert.equal(scan.checksum(Uint8Array.of(97)), 0xe40c292c);
JS
