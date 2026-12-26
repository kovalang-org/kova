// Brotli each response separately. Count even the page assets that may load later.
import {readFileSync, readdirSync} from 'node:fs';
import {join} from 'node:path';
import {brotliCompressSync, constants} from 'node:zlib';

const [directory, mode] = process.argv.slice(2);
const kit = mode === '--kit';
// Last complete page, for reporting growth. Only the total is a limit.
const previous = {compiler: 4_660_562, std: 1_143_038, page: 108_347};
const sizes = {compiler: 0, std: 0, page: 0};
let raw = 0;
for (const entry of readdirSync(directory, {recursive: true, withFileTypes: true})) {
    if (!entry.isFile()) continue;
    const bytes = readFileSync(join(entry.parentPath, entry.name));
    const size = brotliCompressSync(bytes, {params: {[constants.BROTLI_PARAM_QUALITY]: 11}}).length;
    const component = /^(std\.|runtime-dev\.o|header-)/.test(entry.name) ? 'std'
        : kit || /^(app|compiler|kit|tasks|trace)\./.test(entry.name) ? 'compiler' : 'page';
    sizes[component] += size;
    raw += bytes.length;
    console.log(`${entry.name}: ${bytes.length} bytes, ${size} Brotli`);
}
const reserve = kit ? 125_000 : 0;
const total = sizes.compiler + sizes.std + sizes.page;
console.log(`playground: ${raw} bytes, ${total} Brotli${kit ? ` + ${reserve} reserved for page` : ''}`);
if (total + reserve > 6_000_000) {
    const changes = Object.entries(sizes).map(([part, size]) => {
        if (kit && part === 'page') return `page: ${reserve} reserved`;
        const delta = size - previous[part];
        return `${part}: ${size} (${delta >= 0 ? '+' : ''}${delta})`;
    });
    throw Error(`Reduce the playground first load to 6,000,000 bytes. ${changes.join('; ')}`);
}
