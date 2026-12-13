//! Ranked documentation search: a build-time inverted index and a local package supplement.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const max_hits = 10;
const preview_lines = 25;
const synonym_weight = 0.60;
// BM25 normalizes a body's length against this fixed pivot, not against the corpus's own average: a
// document's score then rests on its own text and on how many documents hold each query word, so rewording
// one document (std's or a local package's) can't reorder the matches of a query whose words it neither
// gains nor loses. Adding or removing a document still moves every score a little, through the query
// words' idf. 47 is std's average body when the pivot was fixed (79157 words over 1680 documents, the
// `body_len` sum over std's index); a local package's documents barely moved that average, as std's
// outnumber them, so this ranks as the average did. Revisit if std's average drifts far from it (below
// about 30 or above about 70 words): long bodies would then be judged against a length few documents have.
const pivot_body_len = 47;

pub const Mode = enum { search, miss };

pub const Document = struct {
    target: []const u8,
    kind: []const u8,
    summary: []const u8,
    preview: []const u8 = "",
    aliases: []const []const u8 = &.{},
    lead: []const u8 = "",
    recipe: bool = false,
    // The heading or symbol name is strongest. Parent titles, aliases and signatures
    // give context without ranking every section/member like the parent itself.
    name: []const []const u8,
    name_key: []const u8 = "", // heading or qualified API name as a single compound
    context: []const []const u8 = &.{},
    body: []const []const u8 = &.{},
};

// The generator and compiler may run on different targets. Use alignment-one records
// with explicit little-endian integers: the compiler borrows the embedded tables as-is.
const Int = [4]u8;
fn encode(n: usize) Int {
    var bytes: Int = undefined;
    std.mem.writeInt(u32, &bytes, @intCast(n), .little);
    return bytes;
}
fn decode(bytes: Int) u32 {
    return std.mem.readInt(u32, &bytes, .little);
}
const Range = extern struct {
    start: Int,
    len: Int,

    fn init(start: usize, len: usize) Range {
        return .{ .start = encode(start), .len = encode(len) };
    }

    fn get(r: Range, comptime T: type, items: []const T) []const T {
        return items[decode(r.start)..][0..decode(r.len)];
    }
};
const Row = extern struct {
    target: Range,
    aliases: Range,
    lead: Range,
    name_key: Range,
    kind: Range,
    summary: Range,
    preview: Range,
    body_len: Int,
    recipe: u8,
};
const Term = extern struct { word: Range, postings: Range };
const Posting = extern struct {
    doc: Int,
    counts: [4]u8, // name, context, body, lead
};

pub const Index = struct {
    rows: []const Row = &.{},
    text: []const u8 = "",
    terms: []const Term = &.{},
    postings: []const Posting = &.{},

    pub fn write(ix: Index, out: *Writer) Writer.Error!void {
        inline for (.{ ix.rows, ix.text, ix.terms, ix.postings }) |table| {
            try out.writeAll(&encode(table.len));
            try out.writeAll(std.mem.sliceAsBytes(table));
        }
    }

    /// Only reads a trusted blob generated in the same build, not an on-disk cache.
    pub fn read(bytes: []const u8) Index {
        var rest = bytes;
        return .{
            .rows = takeTable(Row, &rest),
            .text = takeTable(u8, &rest),
            .terms = takeTable(Term, &rest),
            .postings = takeTable(Posting, &rest),
        };
    }

    fn lowerBound(ix: Index, word: []const u8) usize {
        var lo: usize = 0;
        var hi = ix.terms.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, ix.terms[mid].word.get(u8, ix.text), word) == .lt) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn find(ix: Index, word: []const u8) []const Posting {
        const at = ix.lowerBound(word);
        if (at == ix.terms.len or !std.mem.eql(u8, word, ix.terms[at].word.get(u8, ix.text))) return &.{};
        return ix.terms[at].postings.get(Posting, ix.postings);
    }
};

fn takeTable(comptime T: type, rest: *[]const u8) []const T {
    const end = 4 + @as(usize, decode(rest.*[0..4].*)) * @sizeOf(T);
    const table = std.mem.bytesAsSlice(T, rest.*[4..end]);
    rest.* = rest.*[end..];
    return table;
}

pub const Builder = struct {
    arena: Allocator,
    rows: std.ArrayList(Row) = .empty,
    text: std.ArrayList(u8) = .empty,
    inverted: std.StringHashMapUnmanaged(std.ArrayList(Posting)) = .empty,
    // Reuse the scratch hash table for each document; duplicate a word only when it
    // first enters the index. The key bytes must not borrow the iterator's buffer.
    counts: std.StringHashMapUnmanaged([4]u8) = .empty,

    pub fn add(b: *Builder, doc: Document) Allocator.Error!void {
        var body_len: usize = 0;
        const lead = firstLine(doc.lead);
        b.counts.clearRetainingCapacity();
        for ([_][]const []const u8{ doc.name, doc.context, doc.body, &.{lead} }, 0..) |field, f| {
            for (field) |part| {
                var it: Tokens = .{ .text = part };
                while (it.next()) |word| {
                    if (f == 2) body_len += 1;
                    try b.countTerm(word, f);
                }
            }
        }
        var key: Tokens = .{ .text = doc.name_key };
        const name_key = if (key.next()) |word| if (key.compound) word else "" else "";
        if (name_key.len != 0) try b.countTerm(name_key, 0);
        const id = encode(b.rows.items.len);
        var words = b.counts.iterator();
        while (words.next()) |pair| {
            try b.inverted.getPtr(pair.key_ptr.*).?.append(b.arena, .{ .doc = id, .counts = pair.value_ptr.* });
        }
        const preview = std.mem.trim(u8, doc.preview, " \t\r\n");
        try b.rows.append(b.arena, .{
            .target = try b.store(doc.target),
            .aliases = try b.store(try std.mem.join(b.arena, "\x00", doc.aliases)),
            .kind = try b.store(doc.kind),
            .summary = try b.store(firstLine(doc.summary)),
            .lead = try b.store(lead),
            .name_key = try b.store(name_key),
            .preview = try b.store(if (std.mem.countScalar(u8, preview, '\n') < preview_lines) preview else ""),
            .body_len = encode(body_len),
            .recipe = @intFromBool(doc.recipe),
        });
    }

    fn countTerm(b: *Builder, word: []const u8, field: usize) Allocator.Error!void {
        const inv = try b.inverted.getOrPut(b.arena, word);
        if (!inv.found_existing) {
            inv.key_ptr.* = try b.arena.dupe(u8, word);
            inv.value_ptr.* = .empty;
        }
        const count = try b.counts.getOrPut(b.arena, inv.key_ptr.*);
        if (!count.found_existing) count.value_ptr.* = @splat(0);
        count.value_ptr[field] +|= 1;
    }

    fn store(b: *Builder, text: []const u8) Allocator.Error!Range {
        const range: Range = .init(b.text.items.len, text.len);
        try b.text.appendSlice(b.arena, text);
        return range;
    }

    pub fn finish(b: *Builder) Allocator.Error!Index {
        const words = try b.arena.alloc([]const u8, b.inverted.count());
        var it = b.inverted.keyIterator();
        for (words) |*word| word.* = it.next().?.*;
        std.mem.sort([]const u8, words, {}, struct {
            fn lt(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.order(u8, a, c) == .lt;
            }
        }.lt);
        const terms = try b.arena.alloc(Term, words.len);
        var postings: std.ArrayList(Posting) = .empty;
        for (terms, words) |*term, word| {
            const list = b.inverted.get(word).?.items;
            term.* = .{ .word = try b.store(word), .postings = .init(postings.items.len, list.len) };
            try postings.appendSlice(b.arena, list);
        }
        return .{
            .rows = b.rows.items,
            .text = b.text.items,
            .terms = terms,
            .postings = postings.items,
        };
    }
};

fn firstLine(text: []const u8) []const u8 {
    return std.mem.trim(u8, text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len], " \t");
}

// Yield the compound as well as its parts. Preserve hyphens for diagnostic codes;
// normalize CamelCase compounds to snake_case so FileReader and file_reader agree.
const Tokens = struct {
    text: []const u8,
    pos: usize = 0,
    parts: []const u8 = "",
    compound: bool = false,
    buf: [128]u8 = undefined,

    fn next(it: *Tokens) ?[]const u8 {
        while (true) {
            it.compound = false;
            if (it.parts.len != 0) {
                const p = it.parts;
                var end: usize = 1;
                while (end < p.len and std.ascii.isAlphanumeric(p[end]) and !camelBoundary(p, end)) : (end += 1) {}
                it.parts = std.mem.trimStart(u8, p[end..], "_-");
                if (it.lower(p[0..end])) |word| {
                    if (useful(word)) return stem(word);
                }
                continue;
            }
            const text = it.text;
            while (it.pos < text.len) : (it.pos += 1) {
                const rest = text[it.pos..];
                for ([_][]const u8{ "[]t", "?t", "t!e" }) |form| {
                    if (rest.len < form.len or !std.ascii.eqlIgnoreCase(rest[0..form.len], form)) continue;
                    if (rest.len > form.len and (std.ascii.isAlphanumeric(rest[form.len]) or rest[form.len] == '_')) continue;
                    it.pos += form.len;
                    return form;
                }
                if (std.ascii.isAlphanumeric(rest[0])) break;
            }
            if (it.pos == text.len) return null;
            const start = it.pos;
            it.pos += 1;
            while (it.pos < text.len) : (it.pos += 1) {
                const c = text[it.pos];
                if (std.ascii.isAlphanumeric(c)) continue;
                if ((c == '_' or c == '-') and it.pos + 1 < text.len and std.ascii.isAlphanumeric(text[it.pos + 1])) continue;
                break;
            }
            const raw = text[start..it.pos];
            var len: usize = 0;
            for (raw, 0..) |c, i| {
                if (i != 0 and camelBoundary(raw, i)) {
                    if (len == it.buf.len) break;
                    it.buf[len] = '_';
                    len += 1;
                    it.compound = true;
                }
                if (len == it.buf.len) break;
                it.buf[len] = std.ascii.toLower(c);
                len += 1;
                if (c == '_' or c == '-') it.compound = true;
            } else {
                if (it.compound) {
                    it.parts = raw;
                    return it.buf[0..len];
                }
                if (useful(it.buf[0..len])) return stem(it.buf[0..len]);
            }
        }
    }

    fn lower(it: *Tokens, raw: []const u8) ?[]u8 {
        if (raw.len > it.buf.len) return null;
        for (raw, it.buf[0..raw.len]) |c, *dest| dest.* = std.ascii.toLower(c);
        return it.buf[0..raw.len];
    }
};

fn camelBoundary(raw: []const u8, i: usize) bool {
    return std.ascii.isUpper(raw[i]) and (std.ascii.isLower(raw[i - 1]) or
        (std.ascii.isUpper(raw[i - 1]) and i + 1 < raw.len and std.ascii.isLower(raw[i + 1])));
}

fn useful(word: []const u8) bool {
    // Don't let the words in "how do I ..." dominate retrieval. Keep Kova words
    // such as `own`, `mut`, `in` and `try`, even when common in prose or code.
    if (word.len == 1) return word[0] == 'c';
    for ([_][]const u8{ "a", "an", "and", "are", "be", "can", "do", "from", "how", "is", "it", "of", "on", "or", "that", "the", "this", "to", "was", "what", "when", "where", "which", "with", "you" }) |stop| {
        if (std.mem.eql(u8, word, stop)) return false;
    }
    return true;
}

fn stem(word: []u8) []const u8 {
    // Keep this intentionally conservative. Restore silent e for common verbs
    // whose -ed/-ing forms would otherwise miss their API name.
    const restore_e = [_][]const u8{ "clon", "creat", "decod", "declar", "elaps", "encod", "includ", "iterat", "mov", "pars", "replac", "requir", "revers", "serializ", "deserializ", "slic", "truncat", "us", "writ" };
    if (std.mem.endsWith(u8, word, "string")) return word;
    for ([_][]const u8{ "ing", "ed" }) |suffix| {
        if (word.len < suffix.len + 2 or !std.mem.endsWith(u8, word, suffix)) continue;
        const base = word[0 .. word.len - suffix.len];
        for (restore_e) |verb| if (std.mem.eql(u8, base, verb)) {
            word[base.len] = 'e';
            return word[0 .. base.len + 1];
        };
        if (base.len < 3) break;
        const last = base[base.len - 1];
        if (base.len > 3 and last == base[base.len - 2] and std.mem.indexOfScalar(u8, "bdgmnprt", last) != null)
            return base[0 .. base.len - 1];
        return base;
    }
    if (word.len > 4 and std.mem.endsWith(u8, word, "ies")) {
        word[word.len - 3] = 'y';
        return word[0 .. word.len - 2];
    }
    if (word.len > 3 and word[word.len - 1] == 's' and std.mem.indexOfScalar(u8, "siu", word[word.len - 2]) == null) {
        for ([_][]const u8{ "ches", "shes", "sses", "xes", "zzes" }) |suffix| {
            if (std.mem.endsWith(u8, word, suffix)) return word[0 .. word.len - 2];
        }
        return word[0 .. word.len - 1];
    }
    return word;
}

// Search deliberately groups spellings by job, not by interchangeable semantics.
// Foreign names are drawn from checker/habits (containers, strings, io, concurrency,
// encodings, paths, time, net, etc.). The right column is Kova search vocabulary.
// Spell terms as the tokenizer emits them; expansion is one hop, never transitive.
const concepts = [_][2][]const u8{
    .{ "array vec vector array_list arraylist deque", "[]t slice list" },
    .{ "dict hashmap hash_map hashtable hash_table dictionary object unordered_map btree_map", "map" },
    .{ "hashset hash_set unordered_set btree_set", "set" },
    .{ "bisect bisect_left bisect_right lower_bound upper_bound bsearch partition_point search_sorted", "binary_search" },
    .{ "sort_by_key sort_unstable sort_unstable_by stable_sort qsort", "sort" },
    .{ "heapq priority_queue binary_heap heapify heappush heappop extract_min", "min_heap max_heap" },
    .{ "popleft appendleft unshift push_front pop_front add_first", "pop_first list" },
    .{ "retain remove_if delete_func erase_if remove_all", "keep_where filter" },
    .{ "contains_key has_key include", "contain" },
    .{ "length", "len" },
    .{ "with_capacity extend_from_slice append_slice", "reserve append" },
    .{ "rev", "reverse" },
    .{ "async await future promise errgroup waitgroup wait_group join_set join_handle", "taskgroup spawn concurrency" },
    .{ "goroutine thread concurrent", "taskgroup spawn channel concurrency" },
    .{ "mpsc spsc oneshot recv try_recv", "channel sender receiver receive" },
    .{ "rwlock rw_lock rw_mutex lock_guard read_lock write_lock sync atomic", "mutex read_write_mutex lock" },
    .{ "context_cancel cancellation_token abort_controller abort_signal", "stop cancel deadline" },
    .{ "exception throw catch result unwrap except rescue raise", "error t!e try panic" },
    .{ "null nil none option nullable maybe some is_some is_none", "optional ?t" },
    .{ "trait protocol typeclass type_class concept", "interface constraint" },
    .{ "ref reference lifetime borrow", "view mut ownership" },
    .{ "use-after-move", "move" },
    .{ "copy gc", "own clone ownership" },
    .{ "drop defer finally destructor raii", "cleanup hold" },
    .{ "box rc arc pin arena unique_ptr shared_ptr slotmap slot_map", "indirect handle_map" },
    .{ "println printf fmt put console_log", "stdout_print stdout print format" },
    .{ "eprintln eprint eprintf", "stderr_print stderr print" },
    .{ "format_args sprintf fmt_sprintf", "format interpolation" },
    .{ "read_dir ls walkdir walk_dir listdir scandir", "readdir walk fs" },
    .{ "glob fnmatch", "path_matches" },
    .{ "filereader read_file readfile read_to_string open_file openfile fopen slurp read_text", "file_reader read_all read_line" },
    .{ "exactly readfull read_full", "exact read_exact" },
    .{ "write_file writefile write_all atomic_write atomicfile", "file_writer file_draft" },
    .{ "makedir mkdirall mkdir_all", "mkdir" },
    .{ "rmdir unlink rmtree remove_all", "remove remove_tree" },
    .{ "symlink_metadata", "lstat" },
    .{ "pread pwrite truncate ftruncate seek", "random_access_file read_at write_at" },
    .{ "chtime utime utimensat futimen set_modified set_time touch", "set_mtime mtime" },
    .{ "fsync fdatasync sync_all sync_data fullfsync durable", "sync sync_dir" },
    .{ "filepath pathbuf path_buf basename dirname filepath_join normpath", "path join base parent" },
    .{ "json marshal unmarshal encode decode stringify json_parse json_stringify dump load", "serialize deserialize serde" },
    .{ "hexlify unhexlify fromhex encode_to_string decode_string", "hex encode decode" },
    .{ "b64encode b64decode atob btoa urlsafe_b64encode urlsafe_b64decode raw_url_encoding", "base64 encode decode" },
    .{ "b32encode b32decode", "base32 encode decode" },
    .{ "regex regexp split substr substring split_once", "cut index_of string" },
    .{ "strip lstrip rstrip", "trim trim_start trim_end" },
    .{ "strip_prefix cut_prefix removeprefix strip_suffix cut_suffix removesuffix", "trim_prefix trim_suffix" },
    .{ "startswith endswith has_prefix has_suffix", "starts_with ends_with" },
    .{ "tolower toupper to_lowercase to_uppercase casefold equalfold", "lower upper fold unicode ascii" },
    .{ "grapheme wcwidth wcswidth displaywidth display_width stringwidth string_width runewidth column", "width truncate grapheme unicode" },
    .{ "subprocess exec popen shell fork execve", "process command" },
    .{ "exit exit_status exit_code", "main" },
    .{ "argv cli argparse getopt clap flagset", "flag env arg" },
    .{ "getenv environ environ_map user_home_dir homedir", "env home" },
    .{ "server router route fetch request tls serve_http listen_and_serve http_client", "http route client" },
    .{ "listen accept dial socket tcp_stream tcp_listener", "tcp net" },
    .{ "ssl openssl open_ssl tls_config root_ca", "tls client_config" },
    .{ "unsafe ffi extern pointer cstr cstring c_string", "c-abi ptr export c_string" },
    .{ "monotonic perf_counter steady_clock elapse", "instant time" },
    .{ "datetime timestamp unix_time system_time wall_clock", "calendar time" },
    .{ "sleep_for time_after usleep nanosleep", "sleep duration" },
    .{ "os_rng getrandom arc4random secure_random random_bytes", "secret byte random" },
    .{ "thread_rng randrange randint intn", "random below predictable_generator" },
    .{ "assert_eq unittest test_case pytest mock fake", "test expect world" },
};

fn hasTerm(words: []const u8, term: []const u8) bool {
    var it = std.mem.splitScalar(u8, words, ' ');
    while (it.next()) |word| if (std.mem.eql(u8, word, term)) return true;
    return false;
}

const Score = struct { value: f32 = 0, coverage: u32 = 0 };
const NameMatch = enum { none, synonym, literal };
const TargetMatch = enum { none, alias, literal };
const Hit = struct {
    id: usize,
    score: f32,
    target_match: TargetMatch,
    name_match: NameMatch,

    fn outranks(a: Hit, b: Hit) bool {
        if (a.target_match != b.target_match) return @backingInt(a.target_match) > @backingInt(b.target_match);
        if (a.name_match != b.name_match) return @backingInt(a.name_match) > @backingInt(b.name_match);
        return a.score > b.score;
    }
};

fn exactTarget(query: []const u8, ix: Index, row: Row, builtin: bool) bool {
    const target = row.target.get(u8, ix.text);
    if (std.ascii.eqlIgnoreCase(query, target)) return true;
    if (!builtin) return std.mem.startsWith(u8, target, "pkg:") and std.ascii.eqlIgnoreCase(query, target["pkg:".len..]);
    if (std.mem.startsWith(u8, target, "std::")) return std.ascii.eqlIgnoreCase(query, target["std::".len..]);
    if (query.len != target.len + "std::".len or !std.ascii.eqlIgnoreCase(query[0.."std::".len], "std::")) return false;
    const kind = row.kind.get(u8, ix.text);
    if (std.mem.eql(u8, kind, "topic") or std.mem.eql(u8, kind, "section")) return false;
    return std.ascii.eqlIgnoreCase(query["std::".len..], target);
}

fn matchTarget(query: []const u8, ix: Index, row: Row, builtin: bool) TargetMatch {
    // An empty fragment asks for the topic itself. Only then promote its
    // aliases: a bare word like `panic` can name a more specific section.
    const topic = std.mem.eql(u8, row.kind.get(u8, ix.text), "topic");
    const empty_fragment = topic and std.mem.endsWith(u8, query, "#");
    const key = if (empty_fragment) query[0 .. query.len - 1] else query;
    if (exactTarget(key, ix, row, builtin)) return .literal;
    if (topic and !empty_fragment) return .none;
    var aliases = std.mem.tokenizeScalar(u8, row.aliases.get(u8, ix.text), 0);
    while (aliases.next()) |alias| if (std.ascii.eqlIgnoreCase(key, alias)) return .alias;
    return .none;
}

// Guesses that are useful search terms, not spellings the compiler accepts.
// Match the full name: "Metadata" in another module need not mean fs::Stat.
pub fn apiAliases(target: []const u8) []const []const u8 {
    const aliases = .{
        .{ "String.len", &.{"String.is_empty"} },
        .{ "fs::Stat", &.{"fs::Metadata"} },
        .{ "net::ReadHalf", &.{"net::Reader"} },
        .{ "net::WriteHalf", &.{"net::Writer"} },
    };
    inline for (aliases) |pair| if (std.mem.eql(u8, target, pair[0])) return pair[1];
    return &.{};
}

fn hasPhrase(lead: []const u8, query: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCase(lead[from..], query)) |offset| {
        const start = from + offset;
        const end = start + query.len;
        if ((start == 0 or !std.ascii.isAlphanumeric(lead[start - 1])) and
            (end == lead.len or !std.ascii.isAlphanumeric(lead[end]))) return true;
        from = start + 1;
    }
    return false;
}

fn finalName(text: []const u8) []const u8 {
    const sep = std.mem.findLastAny(u8, text, " \t\r\n.:#>") orelse return text;
    return text[sep + 1 ..];
}

fn finalNameSynonym(name: []const u8) []const u8 {
    // A single canonical spelling (`length` -> `len`, `glob` -> `path_matches`)
    // can name the whole symbol, including its qualifier.
    // Broader concept groups only contribute to the lexical score.
    for (concepts) |pair| {
        if (std.mem.indexOfScalar(u8, pair[1], ' ') == null and hasTerm(pair[0], name)) return pair[1];
    }
    return "";
}

const Search = struct {
    indexes: [2]Index,
    totals: []Score,
    peak: []f32,
    lead_weight: f32,

    const Postings = [2][]const Posting;

    fn lookup(s: Search, word: []const u8) Postings {
        return .{ s.indexes[0].find(word), s.indexes[1].find(word) };
    }

    fn addTerm(s: Search, lists: Postings, weight: f32, cap: f32) void {
        const df = lists[0].len + lists[1].len;
        if (df == 0) return;
        const factor = weight * @min(cap, idf(s.totals.len, df));
        var offset: usize = 0;
        for (s.indexes, lists) |ix, postings| {
            for (postings) |p| {
                const doc = decode(p.doc);
                const row = ix.rows[doc];
                const body_len = number(decode(row.body_len));
                // BM25 saturation (k1 = 1.2) per field. Apply length normalization
                // to prose only: a longer identifier/signature isn't less relevant.
                const norm = 0.25 + 0.75 * body_len / pivot_body_len;
                const name_weight: f32 = if (row.recipe != 0) 6.5 else 5;
                const value = number(@intFromBool(p.counts[0] > 0)) * name_weight + bm25(p.counts[1], 1) * 1.6 + bm25(p.counts[2], norm) + number(@intFromBool(p.counts[3] > 0)) * s.lead_weight;
                s.peak[offset + doc] = @max(s.peak[offset + doc], factor * value);
            }
            offset += ix.rows.len;
        }
    }

    fn addPrefixes(s: Search, prefix: []const u8, cap: f32) void {
        if (prefix.len < 3) return;
        var offset: usize = 0;
        for (s.indexes) |ix| {
            for (ix.terms[ix.lowerBound(prefix)..]) |term| {
                const word = term.word.get(u8, ix.text);
                if (!std.mem.startsWith(u8, word, prefix)) break;
                if (word.len == prefix.len) continue;
                const postings = term.postings.get(Posting, ix.postings);
                // Prefix matching is for discovery of names, not arbitrary prose.
                const factor = 0.35 * @min(cap, idf(s.totals.len, postings.len));
                for (postings) |p| {
                    const slot = &s.peak[offset + decode(p.doc)];
                    slot.* = @max(slot.*, factor * 5 * bm25(p.counts[0], 1));
                }
            }
            offset += ix.rows.len;
        }
    }

    fn addQueryWord(s: Search, word: []const u8) bool {
        @memset(s.peak, 0);
        const exact = s.lookup(word);
        const unlimited = std.math.inf(f32);
        const cap = literal: for (exact) |list| {
            for (list) |p| if (p.counts[0] != 0) break :literal idf(s.totals.len, exact[0].len + exact[1].len);
        } else unlimited;
        // A rare alias/completion mustn't outscore a comparable literal name just
        // because the literal also occurs often in prose. If there is no literal
        // name, let a canonical alias outrank even an exact mention in prose.
        s.addTerm(exact, 1, unlimited);
        s.addPrefixes(word, cap);
        var expanded = false;
        for (concepts) |pair| {
            const foreign = hasTerm(pair[0], word);
            const kova = hasTerm(pair[1], word);
            if (!foreign and !kova) continue;
            expanded = true;
            // Use the best alternative, rather than letting a long synonym list
            // outvote a comparable exact match or inflate multi-term coverage.
            for (pair, 0..) |terms, side| {
                if (side == 0 and !kova) continue;
                var it = std.mem.splitScalar(u8, terms, ' ');
                while (it.next()) |other| {
                    if (!std.mem.eql(u8, word, other)) s.addTerm(s.lookup(other), synonym_weight, cap);
                }
            }
        }
        for (s.totals, s.peak) |*total, value| {
            if (value == 0) continue;
            total.value += value;
            total.coverage += 1;
        }
        return expanded;
    }
};

fn number(n: usize) f32 {
    return @floatFromInt(n);
}

fn idf(n: usize, df: usize) f32 {
    return @log(1 + (number(n - df) + 0.5) / (number(df) + 0.5));
}

fn bm25(count: u8, norm: f32) f32 {
    const tf = number(count);
    return (tf * 2.2) / (tf + 1.2 * norm);
}

fn ranked(arena: Allocator, base: Index, local: Index, raw_query: []const u8, hits: *[max_hits]Hit) Allocator.Error![]const Hit {
    const query = std.mem.trim(u8, raw_query, " \t\r\n");
    const count = base.rows.len + local.rows.len;
    if (count == 0) return &.{};
    // Short API spellings and fragments are name queries, not requests for
    // prose; keep a section that mentions `testing` from burying its topic.
    const prose = std.mem.indexOfAny(u8, query, " \t\r\n") != null;
    const s: Search = .{
        .lead_weight = if (prose) 4 else 0,
        .indexes = .{ base, local },
        .totals = try arena.alloc(Score, count),
        .peak = try arena.alloc(f32, count),
    };
    @memset(s.totals, .{});
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var it: Tokens = .{ .text = query };
    while (it.next()) |word| {
        if (seen.contains(word)) continue;
        try seen.put(arena, try arena.dupe(u8, word), {});
        // E.g. `lower_bound` is one job; don't reward unrelated "lower" hits.
        if (s.addQueryWord(word) and it.compound) it.parts = "";
    }
    var len: usize = 0;
    const query_terms = number(@max(1, seen.count()));
    const query_name = finalName(query);
    const synonym = finalNameSynonym(query_name);
    for (s.totals, 0..) |total, id| {
        const builtin = id < base.rows.len;
        const ix = if (builtin) base else local;
        const row = ix.rows[if (builtin) id else id - base.rows.len];
        // A full target beats a recipe mentioning it, regardless of expansions.
        // Also find literal targets that tokenization treats as stop words.
        const target_match = matchTarget(query, ix, row, builtin);
        if (total.coverage == 0 and target_match == .none) continue;
        const name = finalName(row.target.get(u8, ix.text));
        // Don't promote a same-named symbol that ignores the rest of the query.
        const name_match: NameMatch = if (total.coverage != seen.count())
            .none
        else if (std.ascii.eqlIgnoreCase(name, query_name))
            .literal
        else if (synonym.len != 0 and (std.ascii.eqlIgnoreCase(name, synonym) or
            std.mem.eql(u8, row.name_key.get(u8, ix.text), synonym)))
            .synonym
        else
            .none;
        // A phrase in the lead is stronger evidence than the same words scattered
        // through an identifier, signature and body.
        const lead_boost: f32 = if (prose and seen.count() > 1 and hasPhrase(row.lead.get(u8, ix.text), query)) 1.4 else 1;
        const hit: Hit = .{
            .id = id,
            .score = total.value * (1 + number(total.coverage) / query_terms) * lead_boost,
            .target_match = target_match,
            .name_match = name_match,
        };
        var at = len;
        while (at > 0 and hit.outranks(hits[at - 1])) : (at -= 1) {}
        if (at == max_hits) continue;
        len = @min(len + 1, max_hits);
        std.mem.copyBackwards(Hit, hits[at + 1 .. len], hits[at .. len - 1]);
        hits[at] = hit;
    }
    return hits[0..len];
}

pub fn render(arena: Allocator, base: Index, local: Index, query: []const u8, mode: Mode, out: *Writer) !bool {
    var buf: [max_hits]Hit = undefined;
    const hits = try ranked(arena, base, local, query, &buf);
    if (hits.len == 0) return false;
    if (mode == .miss) try out.writeAll("\nsearch matches:\n");
    const limit = if (mode == .miss) @min(hits.len, 5) else hits.len;
    for (hits[0..limit], 1..) |hit, n| {
        const ix = if (hit.id < base.rows.len) base else local;
        const row = ix.rows[if (hit.id < base.rows.len) hit.id else hit.id - base.rows.len];
        try out.print("{d}. {s}  {s}  {s}\n", .{ n, row.target.get(u8, ix.text), row.kind.get(u8, ix.text), row.summary.get(u8, ix.text) });
    }
    const id = hits[0].id;
    const ix = if (id < base.rows.len) base else local;
    const row = ix.rows[if (id < base.rows.len) id else id - base.rows.len];
    const preview = row.preview.get(u8, ix.text);
    if (preview.len > 0) try out.print("\n--- {s} ---\n{s}\n", .{ row.target.get(u8, ix.text), preview });
    return true;
}

test "tokens split identifiers and preserve compounds and diagnostic slugs" {
    var it: Tokens = .{ .text = "fs::FileReader->read_line HTTPServer.move-after-use []T ?T T!E ?Thing" };
    for ([_][]const u8{ "fs", "file_reader", "file", "reader", "read_line", "read", "line", "http_server", "http", "server", "move-after-use", "move", "after", "use", "[]t", "?t", "t!e", "thing" }) |want| {
        try std.testing.expectEqualStrings(want, it.next().?);
    }
    try std.testing.expectEqual(null, it.next());
}

test "light suffix stemming retains the API spellings" {
    var it: Tokens = .{ .text = "sorting sorted reading files String strings parsing writing encoding filtering iterating moved" };
    for ([_][]const u8{ "sort", "sort", "read", "file", "string", "string", "parse", "write", "encode", "filter", "iterate", "move" }) |want| {
        try std.testing.expectEqualStrings(want, it.next().?);
    }
    try std.testing.expectEqual(null, it.next());
}

test "concept spellings agree with the tokenizer" {
    for (concepts) |pair| {
        for (pair) |terms| {
            var words = std.mem.splitScalar(u8, terms, ' ');
            while (words.next()) |word| {
                var it: Tokens = .{ .text = word };
                try std.testing.expectEqualStrings(word, it.next() orelse "");
            }
        }
    }
}

test "build-time tables round trip, rank names and coverage, and discount synonyms" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var b: Builder = .{ .arena = a };
    try b.add(.{ .target = "map", .kind = "struct", .summary = "", .name = &.{"map"} });
    try b.add(.{ .target = "dict", .kind = "struct", .summary = "", .name = &.{"dict"} });
    try b.add(.{ .target = "payload", .kind = "section", .summary = "", .name = &.{"payload"}, .body = &.{"dict payload\ndict dict dict dict"} });
    var encoded: Writer.Allocating = .init(a);
    try (try b.finish()).write(&encoded.writer);
    const ix = Index.read(encoded.written());
    var buf: [max_hits]Hit = undefined;
    const words = try ranked(a, ix, .{}, "dict", &buf);
    try std.testing.expectEqual(@as(usize, 1), words[0].id);
    try std.testing.expectEqual(@as(usize, 0), words[1].id);
    const both = try ranked(a, ix, .{}, "dict payload", &buf);
    try std.testing.expectEqual(@as(usize, 2), both[0].id);
    const prefix = try ranked(a, ix, .{}, "dic", &buf);
    try std.testing.expectEqual(@as(usize, 1), prefix.len);
    try std.testing.expectEqual(@as(usize, 1), prefix[0].id);
}

test "preview cutoff counts non-trailing lines and keeps the result list bounded" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var b: Builder = .{ .arena = a };
    const lines: [26][6]u8 = @splat("line\r\n".*);
    const body = std.mem.sliceAsBytes(&lines);
    const short = try std.mem.concat(a, u8, &.{ "\r\n", body[0 .. 25 * 6], "\r\n" });
    try b.add(.{ .target = "short", .kind = "section", .summary = "First line\nnot on results line", .name = &.{"short"}, .preview = short });
    try b.add(.{ .target = "long", .kind = "section", .summary = "", .name = &.{"long"}, .preview = body });
    for (0..15) |_| try b.add(.{ .target = "modulepath", .kind = "module", .summary = "", .name = &.{"modulepath"} });
    const ix = try b.finish();
    var out: Writer.Allocating = .init(a);
    try std.testing.expect(try render(a, ix, .{}, "short", .search, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n--- short ---\nline\r\n") != null);
    try std.testing.expectEqual(@as(usize, 25), std.mem.count(u8, out.written(), "line\r\n") + 1);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "not on results line") == null);
    out.clearRetainingCapacity();
    try std.testing.expect(try render(a, ix, .{}, "long", .search, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n--- ") == null);
    out.clearRetainingCapacity();
    try std.testing.expect(try render(a, ix, .{}, "modulepath", .search, &out.writer));
    try std.testing.expectEqual(max_hits, std.mem.countScalar(u8, out.written(), '\n'));
}

test "a document's score doesn't move with another document's text" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const prose: [200][]const u8 = @splat("unrelated prose");
    var scores: [2][2]f32 = undefined;
    for (&scores, [_][]const []const u8{ &.{}, &prose }) |*got, other| {
        var b: Builder = .{ .arena = a };
        try b.add(.{ .target = "peek", .kind = "function", .summary = "", .name = &.{"peek"} });
        try b.add(.{ .target = "json", .kind = "function", .summary = "", .name = &.{"json"}, .body = &.{"json body json"} });
        try b.add(.{ .target = "other", .kind = "section", .summary = "", .name = &.{"other"}, .body = other });
        var buf: [max_hits]Hit = undefined;
        const hits = try ranked(a, try b.finish(), .{}, "json peek", &buf);
        for (got, [_]usize{ 0, 1 }) |*score, id| {
            score.* = for (hits) |hit| {
                if (hit.id == id) break hit.score;
            } else unreachable;
        }
    }
    try std.testing.expectEqual(scores[0], scores[1]);
}
