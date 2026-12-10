//! Embedded Markdown topics (`docs/*.md`): frontmatter, section parsing, slugs, and lookup.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc_topics_data = @import("doc_topics");
const std_modules = @import("std_units.zig").std_modules;
const Type = @import("../checked.zig").Type;
const isBuiltinName = @import("../checker/written_types.zig").isBuiltinName;

pub const RawDoc = doc_topics_data.RawDoc;
pub const raw_files: []const RawDoc = doc_topics_data.files;

pub const Section = struct {
    slug: []const u8,
    heading: []const u8,
    body: []const u8,
    aliases: []const []const u8 = &.{},
};

pub const Topic = struct {
    file: []const u8,
    id: []const u8,
    title: []const u8,
    section: []const u8,
    summary: []const u8,
    aliases: []const []const u8,
    /// Markdown body with YAML frontmatter stripped.
    body: []const u8,
    sections: []const Section,
};

pub const ParseError = error{
    MissingFrontmatter,
    UnterminatedFrontmatter,
    MissingRequiredField,
    InvalidSectionAlias,
    OutOfMemory,
};

/// Loads and parses every embedded `docs/*.md` topic, sorted by `id`.
pub fn loadAll(arena: Allocator) ParseError![]const Topic {
    var topics: std.ArrayList(Topic) = .empty;
    for (raw_files) |raw| {
        try topics.append(arena, try parseTopic(arena, raw.file, raw.text));
    }
    std.mem.sort(Topic, topics.items, {}, struct {
        fn lt(_: void, a: Topic, b: Topic) bool {
            return std.mem.order(u8, a.id, b.id) == .lt;
        }
    }.lt);
    return topics.items;
}

pub fn findTopic(topics: []const Topic, id: []const u8) ?*const Topic {
    for (topics) |*t| {
        if (std.mem.eql(u8, t.id, id)) return t;
    }
    return null;
}

pub fn findSection(topic: *const Topic, slug: []const u8) ?*const Section {
    for (topic.sections) |*s| {
        if (std.mem.eql(u8, s.slug, slug)) return s;
    }
    return null;
}

/// Match an inline diagnostic code in prose, not an occurrence inside an example.
pub fn mentionsDiagnostic(section: *const Section, span: []const u8) bool {
    var fence: ?Fence = null;
    var lines = std.mem.splitScalar(u8, section.body, '\n');
    while (lines.next()) |line| {
        if (fence) |open| {
            if (isClosingFence(line, open.char, open.len)) fence = null;
        } else if (openingFence(line)) |open| {
            fence = open;
        } else if (std.mem.indexOf(u8, line, span) != null) {
            return true;
        }
    }
    return false;
}

pub fn overview(topics: []const Topic) ?*const Topic {
    return findTopic(topics, "overview");
}

/// Parses a single Markdown document with YAML frontmatter and `## Heading` sections.
pub fn parseTopic(arena: Allocator, file: []const u8, raw: []const u8) ParseError!Topic {
    const first_nl = std.mem.indexOfScalar(u8, raw, '\n') orelse return error.MissingFrontmatter;
    if (!std.mem.eql(u8, trimCr(raw[0..first_nl]), "---")) return error.MissingFrontmatter;

    var pos: usize = first_nl + 1;
    var fm_end: ?usize = null;
    var body_start: usize = raw.len;

    var id: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var section: ?[]const u8 = null;
    var summary: ?[]const u8 = null;
    var aliases: std.ArrayList([]const u8) = .empty;
    var in_aliases_list = false;
    var in_section_aliases = false;
    var section_aliases: std.StringHashMapUnmanaged([]const []const u8) = .empty;

    while (pos <= raw.len) {
        const line_end = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse raw.len;
        const line = trimCr(raw[pos..line_end]);
        const next_pos = if (line_end < raw.len) line_end + 1 else raw.len + 1;

        if (std.mem.eql(u8, line, "---")) {
            fm_end = pos;
            body_start = if (line_end < raw.len) line_end + 1 else raw.len;
            break;
        }

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#")) {
            pos = next_pos;
            continue;
        }

        if (in_aliases_list and std.mem.startsWith(u8, trimmed, "- ")) {
            const item = unquote(std.mem.trim(u8, trimmed[2..], " \t"));
            if (item.len > 0) try aliases.append(arena, item);
            pos = next_pos;
            continue;
        }
        in_aliases_list = false;

        if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
            const key = std.mem.trim(u8, trimmed[0..colon], " \t");
            const val = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
            if (in_section_aliases and line.len > trimmed.len) {
                var names: std.ArrayList([]const u8) = .empty;
                try parseInlineList(arena, val, &names);
                const slot = try section_aliases.getOrPut(arena, key);
                if (slot.found_existing or names.items.len == 0) return error.InvalidSectionAlias;
                slot.value_ptr.* = names.items;
                pos = next_pos;
                continue;
            }
            in_section_aliases = std.mem.eql(u8, key, "section_aliases");
            if (std.mem.eql(u8, key, "id")) {
                id = unquote(val);
            } else if (std.mem.eql(u8, key, "title")) {
                title = unquote(val);
            } else if (std.mem.eql(u8, key, "section")) {
                section = unquote(val);
            } else if (std.mem.eql(u8, key, "summary")) {
                summary = unquote(val);
            } else if (std.mem.eql(u8, key, "aliases")) {
                if (val.len == 0) {
                    in_aliases_list = true;
                } else {
                    try parseInlineList(arena, val, &aliases);
                }
            }
        }
        pos = next_pos;
    }

    if (fm_end == null) return error.UnterminatedFrontmatter;
    const topic_id = id orelse return error.MissingRequiredField;
    const topic_title = title orelse return error.MissingRequiredField;
    const topic_section = section orelse return error.MissingRequiredField;
    const topic_summary = summary orelse return error.MissingRequiredField;
    if (topic_id.len == 0 or topic_title.len == 0 or topic_section.len == 0 or topic_summary.len == 0) {
        return error.MissingRequiredField;
    }

    const body = trimBlankEdges(raw[body_start..]);
    const sections = try parseSections(arena, body);
    for (sections) |*sec| {
        if (section_aliases.fetchRemove(sec.slug)) |aliases_for_slug| sec.aliases = aliases_for_slug.value;
    }
    if (section_aliases.count() != 0) return error.InvalidSectionAlias;

    return .{
        .file = file,
        .id = topic_id,
        .title = topic_title,
        .section = topic_section,
        .summary = topic_summary,
        .aliases = aliases.items,
        .body = body,
        .sections = sections,
    };
}

fn parseSections(arena: Allocator, body: []const u8) Allocator.Error![]Section {
    const Header = struct {
        heading: []const u8,
        slug: []const u8,
        line_start: usize,
        content_start: usize,
    };
    var headers: std.ArrayList(Header) = .empty;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;

    var pos: usize = 0;
    while (pos < body.len) {
        const line_end = std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse body.len;
        const line = trimCr(body[pos..line_end]);
        const next_pos = if (line_end < body.len) line_end + 1 else body.len;

        if (fence_char != 0) {
            if (isClosingFence(line, fence_char, fence_len)) {
                fence_char = 0;
                fence_len = 0;
            }
        } else if (openingFence(line)) |fence| {
            fence_char = fence.char;
            fence_len = fence.len;
        } else if (headingText(line)) |text| {
            const heading = trimTrailingHashes(text);
            if (heading.len > 0) {
                try headers.append(arena, .{
                    .heading = heading,
                    .slug = try slugify(arena, heading),
                    .line_start = pos,
                    .content_start = next_pos,
                });
            }
        }
        pos = next_pos;
    }

    const sections = try arena.alloc(Section, headers.items.len);
    for (headers.items, 0..) |h, i| {
        const end = if (i + 1 < headers.items.len) headers.items[i + 1].line_start else body.len;
        const sec_body = if (h.content_start <= end) trimBlankEdges(body[h.content_start..end]) else "";
        sections[i] = .{
            .slug = h.slug,
            .heading = h.heading,
            .body = sec_body,
        };
    }
    return sections;
}

/// Converts a Markdown heading to a URL-style lowercase hyphen slug.
/// Strips backticks and punctuation cleanly: ``Moves and `own` `` -> `moves-and-own`.
pub fn slugify(arena: Allocator, heading: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var need_dash = false;
    for (heading) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (need_dash and out.items.len > 0) {
                try out.append(arena, '-');
            }
            need_dash = false;
            try out.append(arena, std.ascii.toLower(c));
        } else if (c == ' ' or c == '\t' or c == '-' or c == '_') {
            need_dash = true;
        }
    }
    return out.items;
}

fn parseInlineList(arena: Allocator, raw: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const inner = if (std.mem.startsWith(u8, raw, "[") and std.mem.endsWith(u8, raw, "]"))
        raw[1 .. raw.len - 1]
    else
        raw;
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        const item = unquote(std.mem.trim(u8, part, " \t"));
        if (item.len > 0) try out.append(arena, item);
    }
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn trimCr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

fn trimBlankEdges(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len and (text[start] == '\n' or text[start] == '\r')) : (start += 1) {}
    var end: usize = text.len;
    while (end > start and (text[end - 1] == '\n' or text[end - 1] == '\r' or text[end - 1] == ' ' or text[end - 1] == '\t')) : (end -= 1) {}
    return text[start..end];
}

fn headingText(line: []const u8) ?[]const u8 {
    const left = std.mem.trimStart(u8, line, " ");
    if (line.len - left.len > 3 or left.len < 3 or !std.mem.startsWith(u8, left, "##")) return null;
    if (left[2] != ' ' and left[2] != '\t') return null;
    return std.mem.trim(u8, left[3..], " \t");
}

fn trimTrailingHashes(heading: []const u8) []const u8 {
    var end = heading.len;
    while (end > 0 and heading[end - 1] == '#') : (end -= 1) {}
    if (end < heading.len and (end == 0 or heading[end - 1] == ' ' or heading[end - 1] == '\t')) {
        return std.mem.trimEnd(u8, heading[0..end], " \t");
    }
    return heading;
}

const Fence = struct { char: u8, len: usize };

fn openingFence(line: []const u8) ?Fence {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    if (i >= line.len) return null;
    const ch = line[i];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (i + n < line.len and line[i + n] == ch) : (n += 1) {}
    if (n < 3) return null;
    if (ch == '`' and std.mem.indexOfScalar(u8, line[i + n ..], '`') != null) return null;
    return .{ .char = ch, .len = n };
}

fn isClosingFence(line: []const u8, ch: u8, min_len: usize) bool {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    var n: usize = 0;
    while (i + n < line.len and line[i + n] == ch) : (n += 1) {}
    if (n < min_len) return false;
    return std.mem.trim(u8, line[i + n ..], " \t").len == 0;
}

// ── Unit Tests ───────────────────────────────────────────────────────────────────────────────

test "slugify produces clean URL-style lowercase hyphen slugs" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    try std.testing.expectEqualStrings("moves-and-own", try slugify(a, "Moves and `own`"));
    try std.testing.expectEqualStrings("views-and-in", try slugify(a, "Views and `in`"));
    try std.testing.expectEqualStrings("sorting", try slugify(a, "Sorting"));
    try std.testing.expectEqualStrings("panic-tests", try slugify(a, "Panic tests"));
    try std.testing.expectEqualStrings(
        "recursive-and-shared-data-indirect-handlemap",
        try slugify(a, "Recursive and shared data (`indirect`, `HandleMap`)"),
    );
    try std.testing.expectEqualStrings("dev-mode-vs-release", try slugify(a, "Dev mode vs `--release`"));
    try std.testing.expectEqualStrings("c-wrapper-marks", try slugify(a, "`#c(...)` wrapper marks"));
    try std.testing.expectEqualStrings("exact-keys-presence-and-omit-null", try slugify(a, "Exact keys, Presence, and omit_null"));
}

test "parseTopic strips frontmatter, parses aliases, and ignores headings in fenced blocks" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const sample =
        \\---
        \\id: demo
        \\title: Demo Topic
        \\section: language
        \\summary: Short summary
        \\aliases: [alpha, beta, "gamma"]
        \\---
        \\
        \\# Demo Topic
        \\
        \\Intro line.
        \\
        \\## First `part`
        \\
        \\Body one.
        \\
        \\```text
        \\## Not a heading
        \\```
        \\
        \\### Subheading stays inside First
        \\
        \\  ## Second ##
        \\
        \\Body two.
        \\
    ;
    const topic = try parseTopic(a, "demo.md", sample);
    try std.testing.expectEqualStrings("demo", topic.id);
    try std.testing.expectEqualStrings("Demo Topic", topic.title);
    try std.testing.expectEqualStrings("language", topic.section);
    try std.testing.expectEqualStrings("Short summary", topic.summary);
    try std.testing.expectEqual(@as(usize, 3), topic.aliases.len);
    try std.testing.expectEqualStrings("alpha", topic.aliases[0]);
    try std.testing.expectEqualStrings("beta", topic.aliases[1]);
    try std.testing.expectEqualStrings("gamma", topic.aliases[2]);
    try std.testing.expect(std.mem.startsWith(u8, topic.body, "# Demo Topic\n"));
    try std.testing.expect(std.mem.indexOf(u8, topic.body, "summary:") == null);
    try std.testing.expectEqual(@as(usize, 2), topic.sections.len);
    try std.testing.expectEqualStrings("first-part", topic.sections[0].slug);
    try std.testing.expectEqualStrings("First `part`", topic.sections[0].heading);
    try std.testing.expect(std.mem.indexOf(u8, topic.sections[0].body, "## Not a heading") != null);
    try std.testing.expect(std.mem.indexOf(u8, topic.sections[0].body, "### Subheading stays inside First") != null);
    try std.testing.expectEqualStrings("second", topic.sections[1].slug);
    try std.testing.expectEqualStrings("Body two.", topic.sections[1].body);
}

test "all embedded docs/*.md parse cleanly, contain no em dashes, and do not clash with std or builtins" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    // Every embedded doc file must be free of em dashes (`—`).
    for (raw_files) |raw| {
        errdefer std.debug.print("em dash found in docs/{s}\n", .{raw.file});
        try std.testing.expect(std.mem.indexOf(u8, raw.text, "\xe2\x80\x94") == null);
    }

    const topics = try loadAll(a);
    try std.testing.expect(topics.len >= 18);
    try std.testing.expect(overview(topics) != null);

    const other_builtins = [_][]const u8{
        "Ptr",     "AnyPtr", "[]T",            "?T",   "Io",     "Cpu",      "Handle",  "HandleMap", "MinHeap", "MaxHeap",
        "Channel", "Mutex",  "ReadWriteMutex", "Stop", "Signal", "Duration", "Instant", "Timestamp", "IoError",
    };

    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    var seen_aliases: std.StringHashMapUnmanaged(void) = .empty;
    for (topics) |t| {
        errdefer std.debug.print("topic docs/{s} (id={s})\n", .{ t.file, t.id });
        // Filename stem matches frontmatter `id`, and IDs are unique.
        try std.testing.expect(std.mem.endsWith(u8, t.file, ".md"));
        try std.testing.expectEqualStrings(t.file[0 .. t.file.len - 3], t.id);
        const gop = try seen_ids.getOrPut(a, t.id);
        try std.testing.expect(!gop.found_existing);

        // Non-empty metadata and sections with unique slugs.
        try std.testing.expect(t.title.len > 0);
        try std.testing.expect(t.section.len > 0);
        try std.testing.expect(t.summary.len > 0);
        try std.testing.expect(t.body.len > 0);
        try std.testing.expect(t.sections.len > 0);
        var seen_slugs: std.StringHashMapUnmanaged(void) = .empty;
        for (t.sections) |sec| {
            try std.testing.expect(sec.slug.len > 0);
            try std.testing.expect(sec.heading.len > 0);
            const sgop = try seen_slugs.getOrPut(a, sec.slug);
            try std.testing.expect(!sgop.found_existing);
            for (sec.aliases) |alias| {
                const key = try std.ascii.allocLowerString(a, alias);
                const agop = try seen_aliases.getOrPut(a, key);
                try std.testing.expect(!agop.found_existing);
            }
        }

        // No topic id clashes with any built-in type.
        try std.testing.expect(Type.fromName(t.id) == null and !isBuiltinName(t.id));
        for (other_builtins) |b| {
            try std.testing.expect(!std.mem.eql(u8, t.id, b));
        }

        // No topic id clashes with a std module's full or short name.
        for (std_modules) |m| {
            try std.testing.expect(!std.mem.eql(u8, t.id, m));
            if (std.mem.lastIndexOf(u8, m, "::")) |sep| {
                try std.testing.expect(!std.mem.eql(u8, t.id, m[sep + 2 ..]));
            }
        }
    }
}

test "the guide's exit statuses say where to report a bug in kova" {
    const cli = for (raw_files) |raw| {
        if (std.mem.eql(u8, raw.file, "cli.md")) break raw.text;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, cli, @import("../bug_report.zig").url ++ " ") != null);
}
