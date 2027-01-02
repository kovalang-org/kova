# Playground compiler kit

From the repository root, with the [development compiler prerequisites](../gate/README.md):

```sh
python3 -B tools/playground/build.py kova-out/kit
```

Choose a new directory. This builds the checkout's compiler with `tools/dev_compiler.py` (or set `KOVA` to the path of a matching compiler with its installed runtime and std). The kit needs no Emscripten. Serve its files together beside the editor, with `.wasm` as `application/wasm` and `.js` and `.mjs` as JavaScript, over HTTPS or on localhost. The kit contains neither the editor nor the runner. It includes the runner's `tasks.mjs` and `trace.mjs` so those match the code the compiler emits.

Start `compiler.js` as a module Worker. After `ready`, send one request at a time, e.g. `{op: 'check', generation: 1, revision: 2, text: 'fn main() {}'}`. The reply repeats both numbers and the operation and gives `status` and `diagnostics`. On success (`ok`), `format` returns `text` and `run` returns `bytes` for a **separate** Worker. Neither the compiler nor the page should instantiate visitor programs. Keep the original text on failure or truncation. Replace the compiler Worker on `discard`, internal error, timeout or cancellation. Don't automatically resubmit the source that stopped it.

`ready.features` advertises `cursor`, `hover` and `fixes`. For `cursor` and `hover` include `offset`, a UTF-16 offset from the start of `text`. All `from` and `to` offsets use the same units, end exclusive. Offsets outside the text or inside a surrogate pair give `status: 'error'` and no editor answer. Diagnostic `line` and byte `column` are one-based. Read editor answers even on `status: 'error'`: a half-written call can have both an error and a signature.

- `cursor` returns nullable `completion` (`from`, `to`, `recheck`, `items`) and `signature` (`label`, `doc`, `parameters`, nullable `active`, indexed from zero). Each item has `label`, `kind`, `detail`, `doc`, `insert`, `args` and `edits`. Replace the completion range with `insert`; if `args` isn't null, append parentheses with those argument placeholders. Apply extra edits such as an import against the same original text.
- `hover` returns null or `{from, to, code, doc}` in `hover`. Treat docs as untrusted Markdown. The Worker fetches the pinned `std.docs.json` after `ready`; help still works without that file.
- A diagnostic can include `from`, `to` and `edits`. Only exact fixes confined to `main.kova` appear; the kit withholds edits that need a trial compile. Apply all `{from, to, text}` edits together to the matching revision. Never infer an edit from a message.

`python3 tools/test.py fast --only playground` stages and release-checks the dependency and root and verifies rejection of a reachable file operation. To build and test in Chrome and Firefox against the command's diagnostics, formatting, programs and `kova lsp` answers, run `python3 -B tools/playground/smoke.py /path/to/kova`. This also measures the kit, reserving 125,000 bytes for the editor, runner, fonts and other page assets. For the complete page run `node tools/playground/size.mjs DIRECTORY` with the same Node version as CI. Include only the files served, not precompressed copies. Each file is compressed separately at Brotli quality 11. The total must fit in 6,000,000 bytes.
