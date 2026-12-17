"""Cold std demands outside the body slice, specified by fixture input.

Resolve declaration spans from the std sources, not the checked recording.
The fixtures doing stdout output demand byte slice equality through std.
Other named demands are from each fixture's list and slice operations and
from their std helpers. These are refusals, not compared specialization rows.
"""

TEMPLATES = {
    'slice_eq': ('slice', b'fn (a: Slice<T: std::Equality>) == (b: Slice<T>) bool {'),
    'slice_len': ('slice', b'fn (xs: Slice<T>).len() usize {'),
    'slice_clone': ('slice', b'fn (xs: Slice<T: std::Clone>).clone() List<T> {'),
    'new': ('list', b'fn List<T>.new() List<T> {'),
    'from': ('list', b'fn List<T>.from(items: own []T) List<T> {'),
    'tail_room': ('list', b'fn (xs: List<T>).tail_room() usize {'),
    'allocation': ('list', b'fn (xs: List<T>).allocation() Ptr<T> {'),
    'grown_room': ('list', b'fn (xs: List<T>).grown_room(least: usize) usize {'),
    'move_allocation': ('list', b'fn (xs: mut List<T>)->move_allocation(room: usize, gap: usize) {'),
    'reserve': ('list', b'fn (xs: mut List<T>)->reserve(n: usize) {'),
    'make_tail_room': ('list', b'fn (xs: mut List<T>)->make_tail_room(n: usize) {'),
    'push': ('list', b'fn (xs: mut List<T>)->push(x: own T) {'),
    'append': ('list', b'fn (xs: mut List<T>)->append(items: own []T) {'),
    'append_copies': ('list', b'fn (xs: mut List<T>)->append_copies(items: []T) {'),
    'clear': ('list', b'fn (xs: mut List<T>)->clear() {'),
    'cleanup': ('list', b'fn (xs: mut List<T>)->cleanup() {'),
    'channel_new': ('channel', b'fn Channel<T>.new(capacity: usize) Channel<T> {'),
    'channel_receive': ('channel', b'fn (from: Receiver<T>).receive(capability: std::Capability) ?T {'),
    'sender_close': ('channel', b'fn (out: own Sender<T>).close() {}'),
    'sender_cleanup': ('channel', b'fn (out: mut Sender<T>)->cleanup() {'),
    'receiver_cleanup': ('channel', b'fn (from: mut Receiver<T>)->cleanup() {'),
    'channel_sender_clone': ('channel', b'fn (out: Sender<T>).clone() Sender<T> {'),
    'channel_receiver_clone': ('channel', b'fn (from: Receiver<T>).clone() Receiver<T> {'),
    'channel_end': ('channel', b'fn end<T>(state: Ptr<u8>, items: Ptr<T>, sender: bool) {'),
    'mutex_cleanup': ('mutex', b'fn (m: mut Mutex<T>)->cleanup() {'),
    'rwmutex_cleanup': ('read_write_mutex', b'fn (m: mut ReadWriteMutex<T>)->cleanup() {'),
    'clone': ('list', b'fn (xs: List<T: std::Clone>).clone() List<T> {'),
    'list_eq': ('list', b'fn (a: List<T: std::Equality>) == (b: List<T>) bool {'),
}

def declaration_keys(std):
    keys = {}
    for name, (module, header) in TEMPLATES.items():
        path = f'{module}.kova'
        source = (std / path).read_bytes()
        start = source.index(header + b'\n')
        end = start + len(header) if header.endswith(b'{}') else source.index(b'\n}', start) + 2
        keys[name] = f'737464\t{path.encode().hex()}\t{start}\t{end}\tfunction\tconcrete'
    return keys


def expected_keys(fixture, demands, keys):
    if not isinstance(demands, dict) or any(
        not isinstance(templates, list) or any(not isinstance(t, str) or t not in keys for t in templates)
        for templates in demands.values()
    ):
        raise ValueError(f'{fixture}: std_skips must map type names to lists of known std templates')
    required = []
    for typ, templates in demands.items():
        arg = f'1:B{len(typ)}:{typ}' if typ != 'Res' else f'1:NA0:L{len(typ)}:{typ}0:'
        required.extend(keys[t] + arg.encode().hex() for t in templates)
    if len(set(required)) != len(required):
        raise ValueError(f'{fixture}: duplicate expected std demand')
    return required
