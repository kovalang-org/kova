//! `kova doc`: exact lookup, search, and export of topics and package APIs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const grammar = @import("cli.zig");
const target_resolution = @import("target.zig");
const api = @import("../api.zig");
const ast = @import("../ast.zig");
const checker = @import("../checker.zig");
const deps = @import("../deps.zig");
const diag = @import("../diag.zig");
const format = @import("../format.zig");
const io_failure = @import("../io_failure.zig");
const lexer = @import("../lexer.zig");
const package = @import("../package.zig");
const parser = @import("../parser.zig");
const targets = @import("../target.zig");
const host = @import("../host/target.zig");
const types = @import("../checker/types.zig");
const readHeaders = @import("c_build.zig").readHeaders;
const isDep = @import("package_io.zig").isDep;
const noFiles = @import("package_io.zig").noFiles;
const openPackage = @import("package_io.zig").openPackage;
const readUnits = @import("package_io.zig").readUnits;
const StdC = @import("std_units.zig").StdC;
const StdUnits = @import("std_units.zig").StdUnits;
const carried_texts = @import("std_units.zig").carried_texts;
const std_files = @import("std_units.zig").std_files;
const std_modules = @import("std_units.zig").std_modules;
const doc_topics = @import("doc_topics.zig");
const doc_search = @import("doc_search.zig");

pub const doc_usage =
    \\usage: kova doc [options] [name]
    \\
    \\  kova doc                      bootstrap overview, Rosetta Stone, topic & std map
    \\  kova doc <target>             exact lookup: topic, topic#section, module, Type, Type.member
    \\  kova doc --search <words...>   ranked search across topics, std, and packages (also -s)
    \\  kova doc --src <symbol>       print symbol source, or compiler-written function body
    \\  kova doc --list [std]          flat one-line-per-symbol dump
    \\  kova doc --json [std]          structured versioned JSON export
    \\  kova doc --lint               check public docs and their links without fetching dependencies
    \\
    \\Disambiguation prefixes: `topic:<id>[#<section>]`, `std::<module>`, `pkg:<module>`
    \\
    \\Quote a name with `->`, `<`, `>` or `[]`: kova doc 'List->push'. Unquoted, the shell
    \\reads `>` as a redirect and writes a file.
    \\
    \\Looks up the nearest package from the working directory.
    \\
;

pub const Visibility = enum { public, internal };

pub const ModuleDoc = struct {
    path: []const u8,
    package: []const u8,
    dep_version: ?[]const u8 = null,
    is_std: bool = false,
    /// Internal-only `std` modules (such as `std::vectors`) that cannot be imported by name
    /// but attach methods to built-in types.
    std_only: bool = false,
    visibility: Visibility = .public,
    overview: api.ModuleOverview = .{},
    files: []const api.File = &.{},
    entries: []const api.Entry = &.{},

    fn forCheck(m: ModuleDoc, check: bool) api.DocModule {
        return .{
            .path = m.path,
            .std_only = m.std_only,
            .overview = m.overview,
            .files = m.files,
            .entries = m.entries,
            .check = check,
        };
    }
};

pub const Workspace = struct {
    topics: []const doc_topics.Topic = &.{},
    modules: []const ModuleDoc = &.{},
    /// Run in a package, even one whose `kova.toml` has errors and so has no `current_pkg`.
    in_package: bool = false,
    current_pkg: ?[]const u8 = null,
    missing_deps: []const deps.Missing = &.{},
    check_deps: []const deps.Found = &.{},
};

pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, opts: grammar.Options, cwd: []const u8) !u8 {
    const std_only = (opts.doc_mode == .list or opts.doc_mode == .json) and opts.doc_target != null;
    const root = if (std_only) null else try target_resolution.nearestPackage(arena, io, cwd);
    if (root) |r| try r.announce(io, arena, err_out, cwd);
    const dir = if (root) |r| r.dir else null;
    return switch (opts.doc_mode) {
        .lint => runLint(arena, io, env, err_out, dir),
        .search => runSearch(arena, io, env, out, err_out, dir, opts.doc_target.?),
        .list => if (dir) |d| listDir(arena, io, out, err_out, d) else listEmbeddedStd(arena, out),
        .json => runJson(arena, io, env, out, err_out, dir, std_only),
        .overview => runOverview(arena, out),
        .lookup => runLookup(arena, io, env, out, err_out, dir, opts.doc_target.?, false),
        .src => runLookup(arena, io, env, out, err_out, dir, opts.doc_target.?, true),
    };
}

/// `std`'s source lives directly in `std/`, beside its C-only manifest. An ordinary
/// package in a directory named `std` with a `src/` still uses the usual layout.
pub fn isStdSource(io: Io, dir: Io.Dir, basename: []const u8) !bool {
    if (!std.mem.eql(u8, basename, "std")) return false;
    dir.access(io, "kova.toml", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    dir.access(io, "src", .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return false;
}

fn listEmbeddedStd(arena: Allocator, out: *Io.Writer) !u8 {
    const mods = try loadStdEmbedded(arena);
    try out.writeAll(api.std_header);
    try printAllEntries(out, mods);
    return 0;
}

fn listDir(arena: Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, path: []const u8) !u8 {
    const loaded = (try loadDocDir(arena, io, path, err_out)) orelse return 1;
    const entries = try api.extract(arena, loaded.parsed, loaded.basename);
    if (loaded.of_std) try out.writeAll(api.std_header);
    try api.print(out, entries);
    return 0;
}

fn printAllEntries(out: *Io.Writer, mods: []const ModuleDoc) !void {
    for (mods) |m| try api.print(out, m.entries);
}

fn runJson(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, dir: ?[]const u8, std_only: bool) !u8 {
    if (std_only) {
        try writeJson(arena, out, try doc_topics.loadAll(arena), try loadStdEmbedded(arena));
    } else {
        const ws = (try loadWorkspace(arena, io, env, dir, err_out, .lookup)) orelse return 1;
        try writeJson(arena, out, ws.topics, ws.modules);
    }
    return 0;
}

fn runLint(arena: Allocator, io: Io, env: *const std.process.Environ.Map, err_out: *Io.Writer, package_dir: ?[]const u8) !u8 {
    const ws = (try loadLocalWorkspace(arena, io, env, package_dir, err_out, .lint)) orelse return 1;
    if (ws.missing_deps.len > 0) {
        for (ws.missing_deps) |missing| try reportUncachedDep(err_out, "error", missing);
        return 1;
    }
    const std_mods = if (ws.modules.len > 0 and ws.modules[0].is_std) &.{} else try loadStdEmbedded(arena);
    const modules = try arena.alloc(api.DocModule, ws.modules.len + std_mods.len);
    for (ws.modules, modules[0..ws.modules.len]) |m, *dm| dm.* = m.forCheck(m.dep_version == null and m.visibility == .public);
    for (std_mods, modules[ws.modules.len..]) |m, *dm| dm.* = m.forCheck(false);

    const issues = try api.checkDocs(arena, modules);
    var diags: diag.List = .{ .arena = arena };
    for (issues) |issue| {
        switch (issue.kind) {
            .missing_module_doc => try diags.warn(issue.src, issue.offset, "missing-module-doc", try diags.print("`{s}` has no module overview", .{issue.module}), try diags.print("add a comment beginning // `{s}` above the first `import` or declaration, then a blank line", .{issue.module})),
            .missing_doc => try diags.warn(issue.src, issue.offset, "missing-doc", try diags.print("`{s}::{s}` has no doc comment", .{ issue.module, issue.symbol }), "add a `//` comment directly above the declaration or its marks"),
            .broken_link => try diags.warn(issue.src, issue.offset, "broken-doc-link", try diags.print("`{s}` does not resolve to a public symbol or module", .{issue.link}), "name a public symbol or module, or remove the backticks if this is not a link"),
        }
    }
    try diag.render(err_out, diags.items.items);
    return if (issues.len == 0) 0 else 1;
}

const JsonTopicSection = struct {
    slug: []const u8,
    heading: []const u8,
    aliases: []const []const u8,
    body: []const u8,
};

const JsonTopic = struct {
    id: []const u8,
    title: []const u8,
    section: []const u8,
    summary: []const u8,
    aliases: []const []const u8,
    sections: []const JsonTopicSection,
    body: []const u8,
};

const JsonEntry = struct {
    kind: []const u8,
    name: []const u8,
    owner: ?[]const u8,
    qualified_name: []const u8,
    declaration: []const u8,
    writable: ?[]const u8,
    operator_forms: ?[]const u8,
    c_call_mark: ?[]const u8,
    comments: []const []const u8,
    file: []const u8,
    line: u32,
};

const JsonModule = struct {
    module: []const u8,
    package: []const u8,
    visibility: []const u8,
    doc: []const []const u8,
    entries: []const JsonEntry,
};

/// The lexer's words, from which an editor grammar is generated.
const JsonSyntax = struct {
    reserved_words: []const []const u8 = &lexer.reserved_words,
    /// Largest first, as the lexer tries them.
    span_units: []const []const u8 = &span_unit_names,
    /// A raw string: `prefix`, as many `hash`es as the text needs, then `"` or, over lines, `"""`;
    /// it closes at the same quotes followed by the same number of `hash`es, and nothing
    /// inside is an escape or a `${…}`.
    raw_string: struct { prefix: []const u8, hash: []const u8 } = .{ .prefix = lexer.raw_prefix, .hash = lexer.raw_hash },

    const span_unit_names = names: {
        var names: [lexer.span_units.len][]const u8 = undefined;
        for (lexer.span_units, &names) |u, *n| n.* = u.name;
        const final = names;
        break :names final;
    };
};

const JsonExport = struct {
    version: u32 = 1,
    topics: []const JsonTopic = &.{},
    modules: []const JsonModule,
    syntax: JsonSyntax = .{},
};

fn writeJson(arena: Allocator, out: *Io.Writer, topics: []const doc_topics.Topic, mods: []const ModuleDoc) !void {
    const json_topics = try arena.alloc(JsonTopic, topics.len);
    for (topics, json_topics) |t, *jt| {
        const secs = try arena.alloc(JsonTopicSection, t.sections.len);
        for (t.sections, secs) |s, *js| {
            js.* = .{
                .slug = s.slug,
                .heading = s.heading,
                .aliases = s.aliases,
                .body = s.body,
            };
        }
        jt.* = .{
            .id = t.id,
            .title = t.title,
            .section = t.section,
            .summary = t.summary,
            .aliases = t.aliases,
            .sections = secs,
            .body = t.body,
        };
    }
    var json_mods: std.ArrayList(JsonModule) = .empty;
    for (mods) |m| {
        const entries = try arena.alloc(JsonEntry, m.entries.len);
        for (m.entries, entries) |e, *je| {
            je.* = .{
                .kind = @tagName(e.kind),
                .name = e.name,
                .owner = e.owner,
                .qualified_name = e.qualified_name,
                .declaration = e.declaration,
                .writable = e.writable,
                .operator_forms = e.operator_forms,
                .c_call_mark = if (e.c_call_mark) |mark| @tagName(mark) else null,
                .comments = e.comments,
                .file = e.file,
                .line = e.line,
            };
        }
        try json_mods.append(arena, .{
            .module = m.path,
            .package = m.package,
            .visibility = @tagName(m.visibility),
            .doc = m.overview.comments,
            .entries = entries,
        });
    }
    const payload: JsonExport = .{ .topics = json_topics, .modules = json_mods.items };
    try std.json.Stringify.value(payload, .{ .whitespace = .indent_2 }, out);
    try out.writeByte('\n');
}

fn runOverview(arena: Allocator, out: *Io.Writer) !u8 {
    const topics = try doc_topics.loadAll(arena);
    const ov = doc_topics.overview(topics) orelse unreachable;
    try out.print("{s}\n", .{ov.body});
    return 0;
}

// ── Workspace Loading ────────────────────────────────────────────────────────────────────────

fn loadStdEmbedded(arena: Allocator) ![]const ModuleDoc {
    var diags: diag.List = .{ .arena = arena };
    const parsed = try arena.alloc(api.File, std_files.len);
    for (std_files, parsed) |f, *p| {
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, f.name, f.text);
        src.in_std = true;
        src.root = false;
        src.module = f.module;
        const lexed = try lexer.tokenize(arena, src.text);
        const tree = try parser.parseStdTokens(arena, src, lexed.tokens, &diags);
        p.* = .{ .src = src, .tree = tree, .lexed = lexed };
    }
    if (diags.items.items.len != 0) return error.InvalidEmbeddedStd;
    const entries = try api.extract(arena, parsed, "std");
    return buildStdModuleDocs(arena, parsed, entries);
}

fn buildStdModuleDocs(arena: Allocator, parsed: []const api.File, entries: []const api.Entry) ![]const ModuleDoc {
    var mod_names: std.ArrayList([]const u8) = .empty;
    for (parsed) |f| {
        const m = f.src.module;
        const seen = for (mod_names.items) |x| {
            if (std.mem.eql(u8, x, m)) break true;
        } else false;
        if (!seen) try mod_names.append(arena, m);
    }
    sortStrings(mod_names.items);
    var mods: std.ArrayList(ModuleDoc) = .empty;
    for (mod_names.items) |m| {
        const mod_entries = try sliceEntriesForModule(arena, entries, m);
        const is_std_only = types.stdOnlyOf(m) != null;
        if (is_std_only and mod_entries.len == 0) continue;
        try mods.append(arena, .{
            .path = m,
            .package = "std",
            .is_std = true,
            .std_only = is_std_only,
            .visibility = .public,
            .overview = if (is_std_only) .{} else try api.moduleDoc(arena, parsed, m),
            .files = parsed,
            .entries = mod_entries,
        });
    }
    return mods.items;
}

/// Loads the API of the standard library's source checkout.
fn loadStdFromDisk(arena: Allocator, io: Io, path: []const u8, err_out: *Io.Writer) !?[]const ModuleDoc {
    const loaded = (try loadDocDir(arena, io, path, err_out)) orelse return null;
    const entries = try api.extract(arena, loaded.parsed, "std");
    return try buildStdModuleDocs(arena, loaded.parsed, entries);
}

const DocDir = struct {
    basename: []const u8,
    of_std: bool,
    parsed: []const api.File,
};

fn loadDocDir(arena: Allocator, io: Io, path: []const u8, err_out: *Io.Writer) !?DocDir {
    const dir = try openPackage(io, path);
    defer dir.close(io);
    const basename = std.fs.path.basename(try Io.Dir.cwd().realPathFileAlloc(io, path, arena));
    const of_std = try isStdSource(io, dir, basename);
    var diags: diag.List = .{ .arena = arena };
    const files = try io_failure.at(.{ .read_package = path }, if (of_std) package.stdFiles(arena, io, dir, &diags) else package.files(arena, io, dir, path, null, &diags));
    if (files.len == 0) {
        try noFiles(err_out, path, &diags);
        return null;
    }
    var packages: package.PackageRows = .{};
    const parsed = try parseDocFiles(arena, io, dir, files, &packages, of_std, &diags);
    if (try reportDiagnostics(err_out, diags.items.items)) return null;
    return .{ .basename = basename, .of_std = of_std, .parsed = parsed };
}

fn parseDocFiles(arena: Allocator, io: Io, dir: Io.Dir, files: []const package.File, packages: *package.PackageRows, of_std: bool, diags: *diag.List) ![]const api.File {
    const read = try readUnits(arena, io, dir, files, packages, &.{}, null, &.{}, of_std);
    const parsed = try arena.alloc(api.File, files.len);
    for (read.units, read.lexed, parsed) |u, lexed, *p| {
        const tree = if (of_std)
            try parser.parseStdTokens(arena, u.src, lexed.tokens, diags)
        else
            try parser.parseIn(arena, u.src, lexed.tokens, diags, read.declared);
        p.* = .{ .src = u.src, .tree = tree, .lexed = lexed };
    }
    return parsed;
}

fn reportDiagnostics(out: *Io.Writer, diagnostics: []diag.Diagnostic) !bool {
    if (diagnostics.len == 0) return false;
    diag.sort(diagnostics);
    try diag.render(out, diag.dropHidden(diagnostics));
    return true;
}

const LocalMode = enum { lookup, search, written, lint };

fn loadWorkspace(arena: Allocator, io: Io, env: *const std.process.Environ.Map, package_dir: ?[]const u8, err_out: *Io.Writer, mode: LocalMode) !?Workspace {
    var ws = (try loadLocalWorkspace(arena, io, env, package_dir, err_out, mode)) orelse return null;
    ws.topics = try doc_topics.loadAll(arena);
    if (ws.modules.len == 0 or !ws.modules[0].is_std) {
        const modules = try std.mem.concat(arena, ModuleDoc, &.{ try loadStdEmbedded(arena), ws.modules });
        sortModules(modules);
        ws.modules = modules;
    }
    return ws;
}

/// Indexes the current package and cached direct dependencies' public modules.
/// Compiler-written source also needs the cached graph for declaration checking.
fn loadLocalWorkspace(arena: Allocator, io: Io, env: *const std.process.Environ.Map, package_dir: ?[]const u8, err_out: *Io.Writer, mode: LocalMode) !?Workspace {
    const target_dir = package_dir orelse {
        if (mode != .lint) return Workspace{};
        try err_out.writeAll("error: no `kova.toml` at or above the working directory; run `kova doc --lint` in a package\n");
        return null;
    };
    const opened = try openPackage(io, target_dir);
    defer opened.close(io);
    const basename = std.fs.path.basename(target_dir);
    if (try isStdSource(io, opened, basename)) {
        if (mode == .search) return Workspace{};
        const mods = (try loadStdFromDisk(arena, io, target_dir, err_out)) orelse return null;
        return .{ .modules = mods, .in_package = true, .current_pkg = "std" };
    }

    var all_mods: std.ArrayList(ModuleDoc) = .empty;
    var manifest_diags: diag.List = .{ .arena = arena };
    const maybe_manifest = try io_failure.at(.{ .read_package = target_dir }, package.readManifest(arena, io, opened, target_dir, &manifest_diags));
    // Outside `--lint`, which reports them with the package's own, errors of `kova.toml` leave the
    // package's own files out, whichever it would have listed, and its note says so.
    const manifest_broken = mode != .lint and (try errorPlaces(arena, manifest_diags.items.items)).len > 0;
    if (manifest_broken) try err_out.writeAll("note: `kova.toml` has errors, so the package is left out of the docs; `kova check` shows them\n");
    var packages: package.PackageRows = .{};
    var current_pkg: ?[]const u8 = null;
    var cached: deps.Cached = .{};

    if (maybe_manifest) |m| {
        current_pkg = m.name;
        var diags: diag.List = .{ .arena = arena };
        const own_files: []const package.File = if (manifest_broken) &.{} else try io_failure.at(.{ .read_package = target_dir }, package.files(arena, io, opened, target_dir, null, &diags));
        if (own_files.len > 0) {
            const parsed = try parseDocFiles(arena, io, opened, own_files, &packages, false, &diags);
            if (mode == .lint and try reportDiagnostics(err_out, diags.items.items)) return null;
            try all_mods.appendSlice(arena, try docsWithoutErrors(arena, err_out, parsed, packages, diags.items.items, m.name, null));
        } else if (mode == .lint) {
            try noFiles(err_out, target_dir, &diags);
            return null;
        } else try noteLeftOut(err_out, m.name, try errorPlaces(arena, diags.items.items));

        cached = try deps.resolveCached(arena, io, env, m, if (mode == .written) .graph else .direct);
        for (cached.found) |d| {
            if (d.package.via != null) continue;
            var dep_diags: diag.List = .{ .arena = arena };
            const dep_files = try package.depPublicFiles(arena, io, d, &dep_diags);
            if (dep_files.len == 0) continue;
            const dep_parsed = try parseDocFiles(arena, io, Io.Dir.cwd(), dep_files, &packages, false, &dep_diags);
            try all_mods.appendSlice(arena, try docsWithoutErrors(arena, err_out, dep_parsed, packages, dep_diags.items.items, d.package.name, d.package.version));
        }
    } else if (mode == .lint) {
        if (try reportDiagnostics(err_out, manifest_diags.items.items)) return null;
    }

    sortModules(all_mods.items);
    return .{
        .modules = all_mods.items,
        .in_package = true,
        .current_pkg = current_pkg,
        .missing_deps = cached.missing,
        .check_deps = if (mode == .written) cached.found else &.{},
    };
}

/// The modules of package `name` from `parsed`, but the files and directories that hold an
/// error of `diags`, which one note names. A lookup in a package with errors still answers
/// from topics, `std`, dependencies and the rest of the package: the docs are needed most
/// while the package doesn't compile.
fn docsWithoutErrors(arena: Allocator, err_out: *Io.Writer, parsed: []const api.File, packages: package.PackageRows, diags: []const diag.Diagnostic, name: []const u8, dep_version: ?[]const u8) ![]const ModuleDoc {
    const left_out = try errorPlaces(arena, diags);
    try noteLeftOut(err_out, name, left_out);
    return buildPackageModuleDocs(arena, try withoutPlaces(arena, parsed, left_out), packages, name, dep_version);
}

/// The files and directories that hold an error of `diags`, sorted.
fn errorPlaces(arena: Allocator, diags: []const diag.Diagnostic) ![]const []const u8 {
    var places: std.ArrayList([]const u8) = .empty;
    for (diags) |d| {
        if (d.warning) continue;
        for (places.items) |p| {
            if (std.mem.eql(u8, p, d.file)) break;
        } else try places.append(arena, d.file);
    }
    sortStrings(places.items);
    return places.items;
}

fn withoutPlaces(arena: Allocator, parsed: []const api.File, places: []const []const u8) ![]const api.File {
    if (places.len == 0) return parsed;
    var kept: std.ArrayList(api.File) = .empty;
    for (parsed) |f| {
        for (places) |p| {
            if (std.mem.eql(u8, p, f.src.name)) break;
        } else try kept.append(arena, f);
    }
    return kept.items;
}

/// One line, however many errors: `kova check` is where they are read.
fn noteLeftOut(err_out: *Io.Writer, pkg_name: []const u8, places: []const []const u8) !void {
    if (places.len == 0) return;
    const shown = @min(places.len, 3);
    try err_out.print("note: package `{s}` has errors, so its docs leave out ", .{pkg_name});
    for (places[0..shown], 0..) |p, i| try err_out.print("{s}{s}", .{ if (i == 0) "" else ", ", p });
    if (places.len > shown) try err_out.print(" and {d} more", .{places.len - shown});
    try err_out.writeAll("; `kova check` shows them\n");
}

fn buildPackageModuleDocs(arena: Allocator, parsed: []const api.File, packages: package.PackageRows, fallback_name: []const u8, dep_version: ?[]const u8) ![]const ModuleDoc {
    const entries = if (dep_version != null)
        try api.extractDependency(arena, parsed, fallback_name)
    else
        try api.extract(arena, parsed, fallback_name);
    var mod_names: std.ArrayList([]const u8) = .empty;
    var pkg_ref: ?*const package.Package = null;
    for (parsed) |f| {
        if (targets.isTest(f.src.name)) continue;
        if (pkg_ref == null) pkg_ref = packages.get(f.src.package);
        const m = if (f.src.module.len > 0) f.src.module else fallback_name;
        const seen = for (mod_names.items) |x| {
            if (std.mem.eql(u8, x, m)) break true;
        } else false;
        if (!seen) try mod_names.append(arena, m);
    }
    sortStrings(mod_names.items);
    var mods: std.ArrayList(ModuleDoc) = .empty;
    for (mod_names.items) |m| {
        const vis: Visibility = if (pkg_ref) |p|
            if (p.exports(m)) .public else .internal
        else
            .public;
        const pkg_name = if (pkg_ref) |p| p.name else fallback_name;
        try mods.append(arena, .{
            .path = m,
            .package = pkg_name,
            .dep_version = dep_version,
            .is_std = false,
            .visibility = vis,
            .overview = try api.moduleDoc(arena, parsed, m),
            .files = parsed,
            .entries = try sliceEntriesForModule(arena, entries, m),
        });
    }
    return mods.items;
}

fn sliceEntriesForModule(arena: Allocator, entries: []const api.Entry, mod_path: []const u8) ![]const api.Entry {
    var out: std.ArrayList(api.Entry) = .empty;
    for (entries) |e| if (std.mem.eql(u8, e.module, mod_path)) try out.append(arena, e);
    return out.items;
}

fn sortStrings(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

fn sortModules(mods: []ModuleDoc) void {
    std.mem.sort(ModuleDoc, mods, {}, struct {
        fn lt(_: void, a: ModuleDoc, b: ModuleDoc) bool {
            if (a.is_std != b.is_std) return a.is_std;
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lt);
}

// ── Exact Lookup, Disambiguation & Suggestions ───────────────────────────────────────────────

const ScopeFilter = enum { any, std_only, pkg_only, topic_only };

const ParsedTarget = struct {
    scope: ScopeFilter,
    /// Full body with `pkg:` or `topic:` stripped (still has `std::` if given).
    body: []const u8,
    /// Topic ID before `#` when a section fragment is given, else `body`.
    topic_id: []const u8,
    /// Optional section slug after `#` (for `topic#section` lookups).
    section_slug: ?[]const u8 = null,
    symbol: api.SymbolPath,
};

fn parseTarget(raw: []const u8) ParsedTarget {
    var scope: ScopeFilter = .any;
    var body = raw;
    if (std.mem.startsWith(u8, raw, "pkg:")) {
        scope = .pkg_only;
        body = raw["pkg:".len..];
    } else if (std.mem.startsWith(u8, raw, "topic:")) {
        scope = .topic_only;
        body = raw["topic:".len..];
    } else if (std.mem.eql(u8, raw, "std") or std.mem.startsWith(u8, raw, "std::")) {
        scope = .std_only;
    }

    if (scope == .any or scope == .topic_only) {
        if (std.mem.indexOfScalar(u8, body, '#')) |hash| {
            return .{
                .scope = .topic_only,
                .body = body,
                .topic_id = body[0..hash],
                .section_slug = body[hash + 1 ..],
                .symbol = .{ .name = body[0..hash] },
            };
        }
    }

    return .{
        .scope = scope,
        .body = body,
        .topic_id = body,
        .symbol = api.SymbolPath.parse(body) orelse .{ .name = body },
    };
}

const Match = union(enum) {
    topic: *const doc_topics.Topic,
    topic_section: struct { topic: *const doc_topics.Topic, section: *const doc_topics.Section },
    module: *const ModuleDoc,
    entry: struct { mod: *const ModuleDoc, entry: *const api.Entry },
    /// Built-in type without a standalone declaration (e.g. `f32x8` in `std::vectors`).
    builtin_owner: struct { mod: *const ModuleDoc, owner: []const u8 },
};

fn scopeAllows(scope: ScopeFilter, mod: *const ModuleDoc) bool {
    return switch (scope) {
        .any => true,
        .std_only => mod.is_std,
        .pkg_only => !mod.is_std,
        .topic_only => false,
    };
}

fn moduleMatches(scope: ScopeFilter, mod: *const ModuleDoc, query_mod: []const u8) bool {
    if (!scopeAllows(scope, mod)) return false;
    if (mod.std_only) return false;
    if (std.mem.eql(u8, mod.path, query_mod)) return true;
    if (scope != .pkg_only and mod.is_std and std.mem.startsWith(u8, mod.path, "std::") and
        std.mem.indexOf(u8, query_mod, "::") == null and
        std.mem.eql(u8, mod.path["std::".len..], query_mod))
    {
        return true;
    }
    return false;
}

fn resolveMatches(arena: Allocator, ws: Workspace, q: ParsedTarget) ![]const Match {
    if (q.body.len == 0) return &.{};
    var matches: std.ArrayList(Match) = .empty;

    if (q.section_slug) |slug| {
        if (doc_topics.findTopic(ws.topics, q.topic_id)) |topic| {
            if (slug.len == 0) {
                try matches.append(arena, .{ .topic = topic });
            } else if (doc_topics.findSection(topic, slug)) |sec| {
                try matches.append(arena, .{ .topic_section = .{ .topic = topic, .section = sec } });
            }
        }
        return matches.items;
    }

    if (q.scope == .topic_only) {
        if (doc_topics.findTopic(ws.topics, q.body)) |topic| {
            try matches.append(arena, .{ .topic = topic });
        }
        return matches.items;
    }

    if (q.symbol.member) |member| {
        if (member.len == 0 or q.symbol.name.len == 0) return &.{};
    } else {
        if (q.symbol.module == null and q.scope == .any) {
            if (doc_topics.findTopic(ws.topics, q.body)) |topic| {
                try matches.append(arena, .{ .topic = topic });
            }
        }
        for (ws.modules) |*mod| {
            if (moduleMatches(q.scope, mod, q.body)) {
                try matches.append(arena, .{ .module = mod });
            }
        }
    }
    try appendSymbols(arena, ws, &matches, q.scope, q.symbol);
    return matches.items;
}

fn appendSymbols(arena: Allocator, ws: Workspace, matches: *std.ArrayList(Match), scope: ScopeFilter, symbol: api.SymbolPath) !void {
    for (ws.modules) |*mod| {
        if (!scopeAllows(scope, mod)) continue;
        const std_root = mod.is_std and (mod.std_only or std.mem.eql(u8, mod.path, "std"));
        if (symbol.module) |path| {
            if (!moduleMatches(scope, mod, path) and !(mod.std_only and std.mem.eql(u8, path, "std"))) continue;
        }
        const pkg_root = ws.current_pkg != null and !mod.is_std and mod.dep_version == null and std.mem.eql(u8, mod.path, ws.current_pkg.?);
        const types_only = symbol.module == null and symbol.member == null and !pkg_root and !(std_root and !mod.std_only);
        var found_decl = false;
        for (symbol.lookup(mod.entries)) |*entry| {
            if (types_only and !entry.kind.isType()) continue;
            try matches.append(arena, .{ .entry = .{ .mod = mod, .entry = entry } });
            found_decl = true;
        }
        if (!found_decl and std_root and symbol.member == null and api.hasAttachments(mod.entries, symbol.name)) {
            try matches.append(arena, .{ .builtin_owner = .{ .mod = mod, .owner = symbol.name } });
        }
    }
}

// Try alternate spellings only after exact lookup, so they cannot hide a real target.
fn recoverSymbol(arena: Allocator, ws: Workspace, q: ParsedTarget) ![]const Match {
    if (q.scope == .topic_only) return &.{};
    var matches: std.ArrayList(Match) = .empty;
    if (std.mem.indexOfScalar(u8, q.body, '.')) |sep| {
        const path = q.body[0..sep];
        if (std.mem.indexOfScalar(u8, path, '<') == null) {
            // The dot after a module can be used in place of `::`, including when
            // the remainder is itself an attached name such as Body.read_all.
            if (api.SymbolPath.parse(q.body[sep + 1 ..])) |tail| {
                if (tail.module == null and tail.name.len != 0) {
                    const scope = if (std.mem.eql(u8, path, "std") and q.scope == .any) .std_only else q.scope;
                    var symbol = tail;
                    symbol.module = path;
                    try appendSymbols(arena, ws, &matches, scope, symbol);
                }
            }
        }
        if (matches.items.len != 0) return matches.items;
    }
    if (q.scope == .pkg_only) return &.{};
    if (q.symbol.member != null and q.symbol.name.len != 0 and std.ascii.isLower(q.symbol.name[0])) {
        // A docs reader often types the conventional value name, e.g. io.within.
        const name = try arena.dupe(u8, q.symbol.name);
        name[0] = std.ascii.toUpper(name[0]);
        var symbol = q.symbol;
        symbol.name = name;
        try appendSymbols(arena, ws, &matches, .std_only, symbol);
    } else if (q.symbol.member == null and q.symbol.module == null and q.scope == .any) {
        for (ws.modules) |*mod| {
            if (!mod.is_std) continue;
            for (mod.entries) |*entry| {
                if (entry.owner == null or (entry.kind != .function and entry.kind != .iterator)) continue;
                if (std.mem.eql(u8, entry.name, q.body)) {
                    try matches.append(arena, .{ .entry = .{ .mod = mod, .entry = entry } });
                }
            }
        }
    }
    return matches.items;
}

fn recoverSection(arena: Allocator, ws: Workspace, q: ParsedTarget) ![]const Match {
    if (q.scope == .pkg_only) return &.{};
    var matches: std.ArrayList(Match) = .empty;
    for (ws.topics) |*topic| {
        for (topic.sections) |*section| {
            for (section.aliases) |alias| {
                if (!std.mem.eql(u8, alias, q.body)) continue;
                try matches.append(arena, .{ .topic_section = .{ .topic = topic, .section = section } });
                break;
            }
        }
    }
    if (matches.items.len != 0 or q.scope != .any or !isDiagnosticSpelling(q.body)) return matches.items;
    const span = try std.fmt.allocPrint(arena, "`{s}`", .{q.body});
    for (ws.topics) |*topic| {
        for (topic.sections) |*section| {
            if (doc_topics.mentionsDiagnostic(section, span)) {
                try matches.append(arena, .{ .topic_section = .{ .topic = topic, .section = section } });
            }
        }
    }
    return matches.items;
}

fn isDiagnosticSpelling(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isLower(text[0]) or std.mem.indexOfScalar(u8, text, '-') == null) return false;
    for (text) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

fn needsPackage(ws: Workspace, q: ParsedTarget) bool {
    if (ws.in_package or q.scope == .topic_only or q.scope == .std_only) return false;
    const sep = std.mem.indexOf(u8, q.body, "::") orelse return false;
    const root = q.body[0..sep];
    if (root.len == 0) return false;
    for (root) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    for (std_modules) |path| {
        if (!std.mem.startsWith(u8, path, "std::")) continue;
        const short = path["std::".len..];
        const first = short[0 .. std.mem.indexOf(u8, short, "::") orelse short.len];
        if (std.mem.eql(u8, root, first)) return false;
    }
    return true;
}

fn runLookup(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, package_dir: ?[]const u8, raw: []const u8, show_src: bool) !u8 {
    const q = parseTarget(raw);
    const written = show_src and wantsWritten(q);
    const ws = (try loadWorkspace(arena, io, env, package_dir, err_out, if (written) .written else .lookup)) orelse return 1;
    const matches = try resolveMatches(arena, ws, q);
    if (written and package_dir != null and shouldCheckWritten(ws, q, matches)) {
        return runWrittenSrcLookup(arena, io, env, out, err_out, package_dir, ws, raw, q, matches);
    }
    return finishLookup(arena, out, err_out, ws, raw, q, matches, show_src);
}

fn finishLookup(arena: Allocator, out: *Io.Writer, err_out: *Io.Writer, ws: Workspace, raw: []const u8, q: ParsedTarget, exact: []const Match, show_src: bool) !u8 {
    var matches = exact;
    if (matches.len == 0) matches = try recoverSymbol(arena, ws, q);
    if (matches.len == 0) matches = try recoverSection(arena, ws, q);
    if (matches.len == 0) {
        if (matchingUncachedDep(ws, q)) |missing| {
            try reportUncachedDep(err_out, "error", missing);
            return 1;
        }
        try reportMiss(arena, err_out, ws, raw, q);
        return 1;
    }
    if (matches.len > 1) {
        try reportAmbiguous(arena, err_out, ws, raw, matches, show_src);
        return 1;
    }
    const m = matches[0];
    if (show_src) {
        return renderSrc(out, err_out, m);
    }
    switch (m) {
        .topic => |t| try renderTopic(out, t),
        .topic_section => |ts| try renderTopicSection(out, ts.section),
        .module => |mod| try renderModule(out, mod),
        .entry => |e| try renderEntry(arena, out, e.mod, e.entry),
        .builtin_owner => |b| try renderBuiltinOwner(arena, out, b.mod, b.owner),
    }
    return 0;
}

fn runSearch(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer, package_dir: ?[]const u8, query: []const u8) !u8 {
    const ws = (try loadLocalWorkspace(arena, io, env, package_dir, err_out, .search)) orelse return 1;
    const found = try renderSearch(arena, ws, query, .search, out);
    for (ws.missing_deps) |missing| try reportUncachedDep(err_out, "note", missing);
    if (!found) {
        try err_out.writeAll("no documentation matches\n");
        return 1;
    }
    return 0;
}

fn renderSearch(arena: Allocator, ws: Workspace, query: []const u8, mode: doc_search.Mode, out: *Io.Writer) !bool {
    const base = doc_search.Index.read(@embedFile("doc_search_index"));
    var builder: doc_search.Builder = .{ .arena = arena };
    try indexModules(&builder, ws.modules, .local);
    return doc_search.render(arena, base, try builder.finish(), query, mode, out);
}

/// Build-time entry point; the same extraction and rendering as exact lookup.
pub fn buildSearchIndex(arena: Allocator) !doc_search.Index {
    var builder: doc_search.Builder = .{ .arena = arena };
    for (try doc_topics.loadAll(arena)) |topic| {
        const context = try std.mem.concat(arena, []const u8, &.{ &.{ topic.id, topic.title }, topic.aliases });
        try builder.add(.{
            .target = topic.id,
            .kind = "topic",
            .summary = topic.summary,
            .aliases = topic.aliases,
            .name = &.{ topic.id, topic.title },
            .context = topic.aliases,
            .body = &.{ topic.summary, topic.body },
        });
        var preview: Io.Writer.Allocating = .init(arena);
        for (topic.sections) |*section| {
            preview.clearRetainingCapacity();
            try renderTopicSection(&preview.writer, section);
            try builder.add(.{
                .target = try std.fmt.allocPrint(arena, "{s}#{s}", .{ topic.id, section.slug }),
                .kind = "section",
                .summary = section.heading,
                .aliases = section.aliases,
                .lead = section.body,
                // Closed up too, as keywords and aliases spell it: "Task groups" is `taskgroup`.
                .name = &.{ section.heading, try std.mem.replaceOwned(u8, arena, section.slug, "-", "") },
                .name_key = try replaceSeparators(arena, section.slug, "-"),
                .recipe = std.mem.eql(u8, topic.section, "recipes"),
                .context = context,
                .body = &.{section.body},
                .preview = preview.written(),
            });
        }
    }
    try indexModules(&builder, try loadStdEmbedded(arena), .builtin);
    return builder.finish();
}

fn indexModules(builder: *doc_search.Builder, modules: []const ModuleDoc, source: enum { builtin, local }) !void {
    const arena = builder.arena;
    var preview: Io.Writer.Allocating = .init(arena);
    for (modules) |*mod| {
        if (source == .local and mod.is_std) continue;
        const short = if (std.mem.startsWith(u8, mod.path, "std::")) mod.path["std::".len..] else mod.path;
        const target = if (mod.is_std) mod.path else try std.fmt.allocPrint(arena, "pkg:{s}", .{mod.path});
        if (!mod.std_only) try builder.add(.{
            .target = target,
            .kind = if (mod.visibility == .internal) "module (internal)" else "module",
            .summary = if (mod.overview.comments.len > 0) mod.overview.comments[0] else "",
            .name = &.{mod.path},
            .body = mod.overview.comments,
        });
        for (mod.entries) |*entry| {
            // The arrow form in a primary header is a writable receiver. Exact
            // lookup accepts either separator, but show the spelling one would call.
            const name = if (entry.owner != null and std.mem.indexOf(u8, entry.declaration, ")->") != null)
                try std.fmt.allocPrint(arena, "{s}->{s}", .{ entry.qualified_name[0 .. entry.qualified_name.len - entry.name.len - 1], entry.name })
            else
                entry.qualified_name;
            const label = if (mod.std_only or (mod.is_std and std.mem.eql(u8, mod.path, "std"))) name else try std.fmt.allocPrint(arena, "{s}::{s}", .{ if (mod.is_std) short else target, name });
            preview.clearRetainingCapacity();
            try renderSymbol(&preview.writer, mod, entry);
            try builder.add(.{
                .target = label,
                .aliases = if (mod.is_std) doc_search.apiAliases(label) else &.{},
                .lead = if (entry.comments.len != 0) entry.comments[0] else "",
                .kind = if (mod.visibility == .internal) try std.fmt.allocPrint(arena, "{s} (internal)", .{@tagName(entry.kind)}) else @tagName(entry.kind),
                .summary = entry.declaration,
                .name = &.{entry.name},
                .name_key = try replaceSeparators(arena, label, ":.- >"),
                .context = &.{ mod.path, entry.qualified_name, entry.declaration, entry.writable orelse "" },
                .body = entry.comments,
                .preview = preview.written(),
            });
        }
    }
}

// Convert a path/slug into a single searchable key (`stdout::print` -> `stdout_print`).
fn replaceSeparators(arena: Allocator, text: []const u8, separators: []const u8) ![]const u8 {
    var parts = std.mem.tokenizeAny(u8, text, separators);
    var key: std.Io.Writer.Allocating = .init(arena);
    while (parts.next()) |part| {
        if (key.written().len != 0) try key.writer.writeByte('_');
        try key.writer.writeAll(part);
    }
    return key.written();
}

fn wantsWritten(q: ParsedTarget) bool {
    const member = q.symbol.member orelse return false;
    if (q.symbol.name.len == 0 or q.scope == .std_only or q.scope == .topic_only) return false;
    return std.mem.eql(u8, member, "serialize") or std.mem.eql(u8, member, "deserialize");
}

fn shouldCheckWritten(ws: Workspace, q: ParsedTarget, matches: []const Match) bool {
    const cur = ws.current_pkg orelse return false;
    if (std.mem.eql(u8, cur, "std")) {
        for (ws.modules) |m| {
            if (!m.is_std) break;
        } else return false;
    }
    // A function found by its exact package module is the only implementation there.
    // A std shorthand (e.g. `json`) can also name a submodule of the current package.
    if (q.symbol.module) |mp| {
        if (matches.len == 1 and matches[0] == .entry) {
            const e = matches[0].entry;
            if (!e.mod.is_std and e.entry.kind == .function and std.mem.eql(u8, e.mod.path, mp)) return false;
        }
    }
    return true;
}

const WrittenLookup = struct {
    methods: []const checker.WrittenMethod = &.{},
    diags: []diag.Diagnostic = &.{},
};

const SrcCandidate = union(enum) {
    syntax: Match,
    written: checker.WrittenMethod,
};

fn runWrittenSrcLookup(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Io.Writer,
    err_out: *Io.Writer,
    package_dir: ?[]const u8,
    ws: Workspace,
    raw: []const u8,
    q: ParsedTarget,
    matches: []const Match,
) !u8 {
    const lookup = try findWrittenMethods(arena, io, env, package_dir, ws, q);
    var candidates: std.ArrayList(SrcCandidate) = .empty;
    for (matches) |m| try candidates.append(arena, .{ .syntax = m });
    for (lookup.methods) |wm| {
        const eff_mod = effectiveWrittenModule(ws, wm);
        const already = !wm.written and for (matches) |m| {
            if (m == .entry) {
                const e = m.entry;
                if (!e.mod.is_std and (e.entry.kind == .function or e.entry.kind == .iterator) and
                    std.mem.eql(u8, e.mod.path, eff_mod) and std.mem.eql(u8, e.entry.file, wm.src.name) and
                    e.entry.line == wm.line and std.mem.eql(u8, e.entry.name, wm.method))
                    break true;
            }
        } else false;
        if (!already) try candidates.append(arena, .{ .written = wm });
    }
    if (candidates.items.len == 0) return finishLookup(arena, out, err_out, ws, raw, q, &.{}, true);
    if (candidates.items.len > 1) {
        try reportAmbiguousSrcCandidates(arena, err_out, ws, raw, candidates.items);
        return 1;
    }
    return switch (candidates.items[0]) {
        .syntax => |m| renderSrc(out, err_out, m),
        .written => |wm| renderWrittenMethod(arena, out, err_out, wm, lookup.diags, ws.missing_deps),
    };
}

fn findWrittenMethods(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    package_dir: ?[]const u8,
    ws: Workspace,
    q: ParsedTarget,
) !WrittenLookup {
    const target_dir = package_dir.?;
    const opened = try openPackage(io, target_dir);
    defer opened.close(io);

    var load_diags: diag.List = .{ .arena = arena };
    const own_files = try io_failure.at(.{ .read_package = target_dir }, package.files(arena, io, opened, target_dir, null, &load_diags));
    var packages: package.PackageRows = .{};
    const own_read = try readUnits(arena, io, opened, own_files, &packages, &.{}, null, &.{}, false);
    var declared = own_read.declared;

    var all_units: std.ArrayList(checker.Unit) = .empty;
    var all_lexed: std.ArrayList(lexer.Lexed) = .empty;
    try all_units.appendSlice(arena, own_read.units);
    try all_lexed.appendSlice(arena, own_read.lexed);

    for (ws.check_deps) |d| {
        var dep_diags: diag.List = .{ .arena = arena };
        const dep_files = try package.depFiles(arena, io, d, &dep_diags);
        if (dep_files.len == 0) continue;
        const dep_read = try readUnits(arena, io, Io.Dir.cwd(), dep_files, &packages, &.{}, null, &.{}, false);
        declared.setUnion(dep_read.declared);
        try all_units.appendSlice(arena, dep_read.units);
        try all_lexed.appendSlice(arena, dep_read.lexed);
    }

    var check_diags: diag.List = .{ .arena = arena };
    for (all_units.items, all_lexed.items) |*u, lexed| {
        u.file = try parser.parseIn(arena, u.src, lexed.tokens, &check_diags, declared);
    }
    // A transitive dependency supplies declarations but cannot make a type a lookup target.
    if (!hasTypeDecl(all_units.items, packages, q.symbol.name)) return .{};

    _ = try readHeaders(arena, io, env, host.target, target_dir, all_units.items, packages, &check_diags, false);
    var std_c_read: StdC = .{ .io = io, .env = env, .target = host.target, .texts = &carried_texts };
    var reached: StdUnits = .{ .c = &std_c_read };
    const std_units = try reached.reached(arena, &check_diags, all_units.items);
    const combined = try std.mem.concat(arena, checker.Unit, &.{ all_units.items, std_units });
    const raw_methods = try checker.writtenMethods(arena, combined, std_modules, packages, &check_diags, q.symbol.name, q.symbol.member.?);

    var filtered: std.ArrayList(checker.WrittenMethod) = .empty;
    for (raw_methods) |wm| {
        if (isDep(wm.src)) {
            const dep = packages.get(wm.src.package).?;
            if (dep.via != null or !wm.public or !dep.exports(wm.module)) continue;
        }
        const eff_mod = effectiveWrittenModule(ws, wm);
        if (q.symbol.module) |mp| {
            if (!writtenModuleMatches(ws, wm, eff_mod, mp)) continue;
        }
        try filtered.append(arena, wm);
    }
    return .{ .methods = filtered.items, .diags = check_diags.items.items };
}

fn hasTypeDecl(units: []const checker.Unit, packages: package.PackageRows, name: []const u8) bool {
    for (units) |u| {
        if (packages.get(u.src.package)) |pkg| if (pkg.via != null) continue;
        for (u.file.decls) |d| switch (d) {
            .@"struct" => |st| if (std.mem.eql(u8, st.name.text, name)) return true,
            .@"enum" => |en| if (std.mem.eql(u8, en.name.text, name)) return true,
            else => {},
        };
    }
    return false;
}

fn effectiveWrittenModule(ws: Workspace, wm: checker.WrittenMethod) []const u8 {
    if (wm.module.len > 0) return wm.module;
    return ws.current_pkg orelse "";
}

fn writtenModuleMatches(ws: Workspace, wm: checker.WrittenMethod, eff_mod: []const u8, mp: []const u8) bool {
    if (std.mem.eql(u8, eff_mod, mp)) return true;
    // A full package module path wins over an optional package-relative spelling;
    // otherwise the path offered to disambiguate a dependency could still be ambiguous.
    for (ws.modules) |mod| {
        if (!mod.is_std and std.mem.eql(u8, mod.path, mp)) return false;
    }
    if (!isDep(wm.src)) if (ws.current_pkg) |pkg_name| {
        if (eff_mod.len > pkg_name.len + 2 and
            std.mem.startsWith(u8, eff_mod, pkg_name) and
            std.mem.startsWith(u8, eff_mod[pkg_name.len..], "::") and
            std.mem.eql(u8, eff_mod[pkg_name.len + 2 ..], mp))
            return true;
    };
    return false;
}

fn reportAmbiguousSrcCandidates(arena: Allocator, err_out: *Io.Writer, ws: Workspace, raw: []const u8, candidates: []const SrcCandidate) !void {
    try err_out.print("error: `{s}` is ambiguous; use one of:\n", .{raw});
    var cmds: std.ArrayList([]const u8) = .empty;
    for (candidates) |c| {
        const cmd = switch (c) {
            .syntax => |m| try disambiguatedCommand(arena, ws, m, true),
            .written => |wm| blk: {
                const eff_mod = effectiveWrittenModule(ws, wm);
                const mod_target = try canonicalPkgModulePath(arena, ws, eff_mod);
                break :blk try std.fmt.allocPrint(arena, "kova doc --src {s}::{s}.{s}", .{ mod_target, wm.type_name, wm.method });
            },
        };
        const dup = for (cmds.items) |x| {
            if (std.mem.eql(u8, x, cmd)) break true;
        } else false;
        if (!dup) try cmds.append(arena, cmd);
    }
    for (cmds.items) |cmd| try err_out.print("  {s}\n", .{cmd});
}

fn renderWrittenMethod(arena: Allocator, out: *Io.Writer, err_out: *Io.Writer, wm: checker.WrittenMethod, diags: []diag.Diagnostic, missing_deps: []const deps.Missing) !u8 {
    if (!wm.written) {
        const src_text = try api.sourceSlice(arena, wm.src, wm.decl_start, wm.decl_marks, wm.decl_end);
        try out.print("// {s}:{d}\n{s}\n", .{ wm.src.name, wm.line, src_text });
        return 0;
    }
    if (wm.erred) {
        var relevant: std.ArrayList(diag.Diagnostic) = .empty;
        for (diags) |d| {
            if (wm.declarationError(d)) try relevant.append(arena, d);
        }
        if (relevant.items.len > 0) {
            diag.sort(relevant.items);
            try diag.render(err_out, diag.dropHidden(relevant.items));
        } else {
            try err_out.print("error: cannot generate `{s}.{s}` because `{s}` has declaration errors\n", .{ wm.type_name, wm.method, wm.type_name });
        }
        for (missing_deps) |missing| try reportUncachedDep(err_out, "note", missing);
        return 1;
    }
    const formatted = try formatWrittenSource(arena, wm.source);
    try out.print("// written by kova from {s}:{d}\n{s}", .{ wm.src.name, wm.line, formatted });
    if (formatted.len == 0 or formatted[formatted.len - 1] != '\n') try out.writeByte('\n');
    return 0;
}

fn formatWrittenSource(arena: Allocator, text: []const u8) ![]const u8 {
    var parse_diags: diag.List = .{ .arena = arena };
    const src = try arena.create(diag.Source);
    src.* = try .init(arena, "<written>", text);
    const tree = parser.parse(arena, src, &parse_diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text,
    };
    if (parse_diags.items.items.len > 0) return text;
    return format.format(arena, text, tree) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text,
    };
}

fn matchingUncachedDep(ws: Workspace, q: ParsedTarget) ?deps.Missing {
    if (q.scope == .std_only or q.scope == .topic_only) return null;
    const first = if (std.mem.indexOf(u8, q.body, "::")) |i| q.body[0..i] else q.body;
    for (ws.missing_deps) |m| if (m.direct and std.mem.eql(u8, m.name, first)) return m;
    return null;
}

fn reportUncachedDep(err_out: *Io.Writer, level: []const u8, missing: deps.Missing) !void {
    try err_out.print("{s}: dependency `{s}` {s} is not in the local cache; run `kova check` in the package directory to fetch it\n", .{ level, missing.name, missing.version });
}

fn disambiguatedCommand(arena: Allocator, ws: Workspace, m: Match, show_src: bool) ![]const u8 {
    const src_flag = if (show_src) "--src " else "";
    const target = switch (m) {
        .topic => |t| try std.fmt.allocPrint(arena, "topic:{s}", .{t.id}),
        .topic_section => |ts| try std.fmt.allocPrint(arena, "topic:{s}#{s}", .{ ts.topic.id, ts.section.slug }),
        .module => |mod| try canonicalModuleTarget(arena, ws, mod),
        .entry => |e| if (e.mod.std_only)
            try std.fmt.allocPrint(arena, "std::{s}", .{e.entry.qualified_name})
        else
            try std.fmt.allocPrint(arena, "{s}::{s}", .{ try canonicalModuleTarget(arena, ws, e.mod), e.entry.qualified_name }),
        .builtin_owner => |b| try std.fmt.allocPrint(arena, "std::{s}", .{b.owner}),
    };
    return std.fmt.allocPrint(arena, "kova doc {s}{f}", .{ src_flag, ShellWord{ .text = target } });
}

/// A word of a command `kova doc` prints, quoted for the shell where it needs it: `->` and
/// `>` unquoted redirect output to a file, `<` reads one, and `[]T` is a glob.
const ShellWord = struct {
    text: []const u8,

    pub fn format(w: ShellWord, out: *Io.Writer) Io.Writer.Error!void {
        const bare = w.text.len != 0 and w.text[0] != '#' and for (w.text) |b| {
            if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "-._/:#", b) == null) break false;
        } else true;
        if (bare) return out.writeAll(w.text);
        try out.print("{f}", .{@import("test_replay.zig").Arg{ .text = w.text, .quote = true }});
    }
};

test ShellWord {
    const cases = [_][2][]const u8{
        .{ "std::List.push", "std::List.push" },
        .{ "topic:ownership#views", "topic:ownership#views" },
        .{ "std::fs::RandomAccessFile->write_at", "'std::fs::RandomAccessFile->write_at'" },
        .{ "std::[]T.sort", "'std::[]T.sort'" },
        .{ "exit code", "'exit code'" },
        .{ "it's", "'it'\\''s'" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{ShellWord{ .text = c[0] }}));
    }
}

fn canonicalModuleTarget(arena: Allocator, ws: Workspace, mod: *const ModuleDoc) ![]const u8 {
    if (mod.is_std) return mod.path;
    return canonicalPkgModulePath(arena, ws, mod.path);
}

fn canonicalPkgModulePath(arena: Allocator, ws: Workspace, mod_path: []const u8) ![]const u8 {
    const root_seg = if (std.mem.indexOf(u8, mod_path, "::")) |i| mod_path[0..i] else mod_path;
    const shadows_std = std.mem.eql(u8, root_seg, "std") or for (ws.modules) |other| {
        if (other.is_std and !other.std_only and std.mem.startsWith(u8, other.path, "std::") and
            std.mem.eql(u8, other.path["std::".len..], root_seg))
            break true;
    } else false;
    const shadows_topic = doc_topics.findTopic(ws.topics, root_seg) != null;
    if (shadows_std or shadows_topic) return std.fmt.allocPrint(arena, "pkg:{s}", .{mod_path});
    return mod_path;
}

fn reportAmbiguous(arena: Allocator, err_out: *Io.Writer, ws: Workspace, raw: []const u8, matches: []const Match, show_src: bool) !void {
    try err_out.print("error: `{s}` is ambiguous; use one of:\n", .{raw});
    var cmds: std.ArrayList([]const u8) = .empty;
    for (matches) |m| {
        const cmd = try disambiguatedCommand(arena, ws, m, show_src);
        const dup = for (cmds.items) |x| {
            if (std.mem.eql(u8, x, cmd)) break true;
        } else false;
        if (!dup) try cmds.append(arena, cmd);
    }
    for (cmds.items) |cmd| try err_out.print("  {s}\n", .{cmd});
}

// ── Rendering ────────────────────────────────────────────────────────────────────────────────

fn renderSrc(out: *Io.Writer, err_out: *Io.Writer, m: Match) !u8 {
    switch (m) {
        .topic => |t| {
            try err_out.print("error: `{s}` is a documentation topic; `--src` expects a code symbol\n", .{t.id});
            return 1;
        },
        .topic_section => |ts| {
            try err_out.print("error: `{s}#{s}` is a documentation topic section; `--src` expects a code symbol\n", .{ ts.topic.id, ts.section.slug });
            return 1;
        },
        .module => |mod| {
            try err_out.print("error: `{s}` is a module; `--src` expects a symbol (for example, a type or function inside `{s}`)\n", .{ mod.path, mod.path });
            return 1;
        },
        .builtin_owner => |b| {
            try err_out.print("error: `{s}` is a built-in type with no source declaration; inspect one of its methods instead\n", .{b.owner});
            return 1;
        },
        .entry => |e| {
            try out.print("// {s}:{d}\n{s}\n", .{ e.entry.file, e.entry.line, e.entry.source });
            return 0;
        },
    }
}

fn renderTopic(out: *Io.Writer, topic: *const doc_topics.Topic) !void {
    try out.print("{s}\n", .{topic.body});
}

fn renderTopicSection(out: *Io.Writer, sec: *const doc_topics.Section) !void {
    try out.print("## {s}\n", .{sec.heading});
    if (sec.body.len > 0) {
        try out.print("\n{s}\n", .{sec.body});
    }
}

fn renderModule(out: *Io.Writer, mod: *const ModuleDoc) !void {
    try out.print("module {s}", .{mod.path});
    if (mod.visibility == .internal) try out.writeAll(" (internal)");
    if (mod.dep_version) |v| try out.print(" (dependency {s} {s})", .{ mod.package, v });
    try out.writeByte('\n');

    if (mod.overview.comments.len > 0) {
        try out.writeByte('\n');
        for (mod.overview.comments) |line| try out.print("{s}\n", .{line});
    }

    var any = false;
    var types_started = false;
    for (mod.entries) |e| {
        if (e.owner != null or !e.kind.isType()) continue;
        if (!types_started) {
            try out.writeAll("\nTypes:\n");
            types_started = true;
            any = true;
        }
        try out.print("  {s}\n", .{e.declaration});
    }

    var consts_started = false;
    for (mod.entries) |e| {
        if (e.owner != null or e.kind != .@"const") continue;
        if (!consts_started) {
            try out.writeAll("\nConstants:\n");
            consts_started = true;
            any = true;
        }
        try out.print("  {s}\n", .{e.declaration});
    }

    var fns_started = false;
    for (mod.entries) |e| {
        if (e.owner != null or (e.kind != .function and e.kind != .iterator)) continue;
        if (!fns_started) {
            try out.writeAll("\nFunctions:\n");
            fns_started = true;
            any = true;
        }
        if (e.c_call_mark) |mark| try out.print("  #c({t})\n", .{mark});
        try out.print("  {s}\n", .{e.declaration});
        if (e.writable) |w| try out.print("  {s}\n", .{w});
        if (e.operator_forms) |forms| try out.print("    also: {s}\n", .{forms});
    }

    if (!any) {
        try out.writeAll("\n(no public declarations)\n");
    }
}

fn renderEntry(arena: Allocator, out: *Io.Writer, mod: *const ModuleDoc, entry: *const api.Entry) !void {
    try renderSymbol(out, mod, entry);
    if (entry.kind.isType()) {
        try renderTypeMembers(arena, out, mod, entry.name);
    }
}

// Search previews a declaration itself, not a catalogue of all of its members.
fn renderSymbol(out: *Io.Writer, mod: *const ModuleDoc, entry: *const api.Entry) !void {
    if (entry.c_call_mark) |mark| try out.print("#c({t})\n", .{mark});
    try out.print("{s}", .{mod.path});
    if (mod.visibility == .internal) try out.writeAll(" (internal)");
    try out.writeAll(": ");
    switch (entry.kind) {
        .field, .variant, .requirement => try out.print("{s}: ", .{entry.owner.?}),
        else => {},
    }
    try out.print("{s}\n", .{entry.declaration});
    if (entry.writable) |w| {
        try out.print("{s}", .{mod.path});
        if (mod.visibility == .internal) try out.writeAll(" (internal)");
        try out.print(": {s}\n", .{w});
    }
    if (entry.operator_forms) |forms| try out.print("  also: {s}\n", .{forms});
    if (entry.comments.len > 0) {
        try out.writeByte('\n');
        for (entry.comments) |line| try out.print("{s}\n", .{line});
    }
}

fn renderBuiltinOwner(arena: Allocator, out: *Io.Writer, mod: *const ModuleDoc, owner: []const u8) !void {
    try out.print("std: pub builtin {s}\n", .{owner});
    try renderTypeMembers(arena, out, mod, owner);
}

fn renderTypeMembers(arena: Allocator, out: *Io.Writer, mod: *const ModuleDoc, type_name: []const u8) !void {
    // The body's members keep the order and docs that explain the type, as written; methods
    // stay sorted for lookup, their docs one `kova doc Type.method` away.
    const sections = [_]struct { title: []const u8, kinds: []const api.Kind, body: bool }{
        .{ .title = "Fields", .kinds = &.{.field}, .body = true },
        .{ .title = "Variants", .kinds = &.{.variant}, .body = true },
        .{ .title = "Requirements", .kinds = &.{.requirement}, .body = true },
        .{ .title = "Methods", .kinds = &.{ .function, .iterator }, .body = false },
    };
    for (sections) |sec| {
        var members: std.ArrayList(api.Entry) = .empty;
        for (mod.entries) |e| {
            const o = e.owner orelse continue;
            if (!std.mem.eql(u8, ast.attachmentBase(o), type_name)) continue;
            if (std.mem.indexOfScalar(api.Kind, sec.kinds, e.kind) == null) continue;
            try members.append(arena, e);
        }
        if (members.items.len == 0) continue;
        if (sec.body) std.mem.sort(api.Entry, members.items, {}, declaredBefore);
        try out.print("\n{s}:\n", .{sec.title});
        for (members.items) |e| {
            if (e.c_call_mark) |mark| try out.print("  #c({t})\n", .{mark});
            try out.print("  {s}\n", .{e.declaration});
            if (e.writable) |w| try out.print("  {s}\n", .{w});
            if (!sec.body) continue;
            for (e.comments) |line| {
                if (line.len == 0) try out.writeByte('\n') else try out.print("    {s}\n", .{line});
            }
        }
    }
}

fn declaredBefore(_: void, a: api.Entry, b: api.Entry) bool {
    const order = std.mem.order(u8, a.file, b.file);
    return if (order != .eq) order == .lt else a.name_start < b.name_start;
}

// ── "Did You Mean" Suggestions ───────────────────────────────────────────────────────────────

const Suggestion = struct {
    label: []const u8,
    score: u32,
};

fn reportMiss(arena: Allocator, err_out: *Io.Writer, ws: Workspace, raw: []const u8, q: ParsedTarget) !void {
    try err_out.print("error: `{s}` not found\n", .{raw});
    if (needsPackage(ws, q)) {
        try err_out.writeAll("to see a dependency's docs, run `cd <package dir> && kova doc <target>`\n");
    }
    _ = try renderSearch(arena, ws, raw, .miss, err_out);
    const suggestions = try findSuggestions(arena, ws, raw);
    if (suggestions.len > 0) {
        try err_out.writeAll("\ndid you mean:\n");
        for (suggestions) |s| try err_out.print("  {s}\n", .{s.label});
    }
    if (raw.len > 0) try err_out.print("\ntry: kova doc --search {f}\n", .{ShellWord{ .text = raw }});
    for (ws.missing_deps) |missing| if (missing.direct) try reportUncachedDep(err_out, "note", missing);
}

fn findSuggestions(arena: Allocator, ws: Workspace, raw: []const u8) ![]const Suggestion {
    const q = parseTarget(raw);
    const q_norm = try normalizedQuery(arena, q);
    if (q_norm.len == 0) return &.{};
    var candidates: std.ArrayList(Suggestion) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (q.scope == .any or q.scope == .topic_only) {
        for (ws.topics) |*topic| {
            if (q.section_slug) |q_slug| {
                for (topic.sections) |sec| {
                    const sec_label = try std.fmt.allocPrint(arena, "{s}#{s}", .{ topic.id, sec.slug });
                    if (scoreTopicSectionCandidate(q.topic_id, q_slug, q_norm, topic.id, sec.slug, sec_label)) |sc| {
                        try addSuggestion(arena, &candidates, &seen, sec_label, sc);
                    }
                }
            } else if (q.symbol.member == null and q.symbol.module == null) {
                const topic_label = try displayTopicName(arena, ws, q.scope, topic.id);
                if (scoreTopicCandidate(q.symbol.name, topic)) |sc| {
                    try addSuggestion(arena, &candidates, &seen, topic_label, sc);
                }
                for (topic.sections) |sec| {
                    if (scoreBareSectionCandidate(q.symbol.name, sec.slug)) |sc| {
                        const sec_label = try std.fmt.allocPrint(arena, "{s}#{s}", .{ topic.id, sec.slug });
                        try addSuggestion(arena, &candidates, &seen, sec_label, sc);
                    }
                }
            }
        }
    }

    for (ws.modules) |*mod| {
        if (!scopeAllows(q.scope, mod)) continue;
        if (!mod.std_only) {
            const mod_label = try displayModuleName(arena, ws, mod);
            if (q.symbol.member == null) {
                if (scoreCandidate(q, q_norm, mod_label, mod.path, null, null)) |sc| {
                    try addSuggestion(arena, &candidates, &seen, mod_label, sc);
                }
            }
        }
        for (mod.entries) |e| {
            const label = try displayEntryName(arena, ws, mod, e);
            if (scoreCandidate(q, q_norm, label, mod.path, e.owner, e.name)) |sc| {
                try addSuggestion(arena, &candidates, &seen, label, sc);
            }
        }
    }

    std.mem.sort(Suggestion, candidates.items, {}, struct {
        fn lt(_: void, a: Suggestion, b: Suggestion) bool {
            if (a.score != b.score) return a.score < b.score;
            return std.mem.order(u8, a.label, b.label) == .lt;
        }
    }.lt);

    const limit = @min(candidates.items.len, 5);
    return candidates.items[0..limit];
}

fn addSuggestion(arena: Allocator, list: *std.ArrayList(Suggestion), seen: *std.StringHashMapUnmanaged(void), label: []const u8, score: u32) !void {
    const gop = try seen.getOrPut(arena, label);
    if (gop.found_existing) return;
    try list.append(arena, .{ .label = label, .score = score });
}

fn normalizedQuery(arena: Allocator, q: ParsedTarget) ![]const u8 {
    if (q.symbol.member) |m| {
        if (q.symbol.module) |mp| return std.fmt.allocPrint(arena, "{s}::{s}.{s}", .{ mp, q.symbol.name, m });
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ q.symbol.name, m });
    }
    return q.body;
}

fn displayModuleName(arena: Allocator, ws: Workspace, mod: *const ModuleDoc) ![]const u8 {
    return canonicalModuleTarget(arena, ws, mod);
}

fn displayTopicName(arena: Allocator, ws: Workspace, scope: ScopeFilter, topic_id: []const u8) ![]const u8 {
    if (scope == .topic_only) return std.fmt.allocPrint(arena, "topic:{s}", .{topic_id});
    const collides = for (ws.modules) |*mod| {
        if (moduleMatches(.any, mod, topic_id)) break true;
    } else false;
    if (collides) return std.fmt.allocPrint(arena, "topic:{s}", .{topic_id});
    return topic_id;
}

fn scoreTopicCandidate(query: []const u8, topic: *const doc_topics.Topic) ?u32 {
    if (query.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(query, topic.id)) return 2;
    for (topic.aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(query, alias)) return 18;
    }
    if (query.len >= 3 and std.ascii.startsWithIgnoreCase(topic.id, query)) return 24;
    const d = editDistanceIgnoreCase(query, topic.id);
    const max_d: u32 = @max(2, @as(u32, @intCast(@min(query.len, topic.id.len))) / 3);
    if (query.len >= 2 and d <= max_d) return 20 + d * 5;
    if (query.len >= 4 and std.ascii.findIgnoreCase(topic.id, query) != null) return 65;
    return null;
}

fn scoreBareSectionCandidate(query: []const u8, slug: []const u8) ?u32 {
    if (query.len < 3) return null;
    if (std.ascii.eqlIgnoreCase(query, slug)) return 8;
    if (query.len >= 4 and std.ascii.startsWithIgnoreCase(slug, query)) return 42;
    const d = editDistanceIgnoreCase(query, slug);
    const max_d: u32 = @max(1, @as(u32, @intCast(@min(query.len, slug.len))) / 4);
    if (query.len >= 4 and d <= max_d) return 28 + d * 5;
    return null;
}

fn scoreTopicSectionCandidate(q_topic: []const u8, q_slug: []const u8, q_norm: []const u8, topic_id: []const u8, slug: []const u8, label: []const u8) ?u32 {
    if (std.ascii.eqlIgnoreCase(q_norm, label)) return 1;
    const td = editDistanceIgnoreCase(q_topic, topic_id);
    const sd = editDistanceIgnoreCase(q_slug, slug);
    if (td <= 2) {
        if (std.ascii.eqlIgnoreCase(q_slug, slug)) return 4 + td * 4;
        const max_sd: u32 = @max(2, @as(u32, @intCast(q_slug.len)) / 2);
        if (q_slug.len > 0 and sd <= max_sd) return 14 + td * 4 + sd * 4;
        if (q_slug.len >= 3 and std.ascii.findIgnoreCase(slug, q_slug) != null) return 32 + td * 4;
    }
    const full_d = editDistanceIgnoreCase(q_norm, label);
    const max_full: u32 = @max(2, @as(u32, @intCast(q_norm.len)) / 3);
    if (full_d <= max_full) return 50 + full_d * 4;
    return null;
}

fn displayEntryName(arena: Allocator, ws: Workspace, mod: *const ModuleDoc, e: api.Entry) ![]const u8 {
    if (mod.is_std and (std.mem.eql(u8, mod.path, "std") or mod.std_only)) {
        return e.qualified_name;
    }
    if (mod.is_std and std.mem.startsWith(u8, mod.path, "std::")) {
        const short_mod = mod.path["std::".len..];
        const collides = for (ws.modules) |other| {
            if (!other.is_std and std.mem.eql(u8, other.path, short_mod)) break true;
        } else false;
        const prefix = if (collides) mod.path else short_mod;
        return std.fmt.allocPrint(arena, "{s}::{s}", .{ prefix, e.qualified_name });
    }
    const mod_name = try canonicalModuleTarget(arena, ws, mod);
    return std.fmt.allocPrint(arena, "{s}::{s}", .{ mod_name, e.qualified_name });
}

/// Lower score is better; null means not close enough to suggest.
fn scoreCandidate(q: ParsedTarget, q_norm: []const u8, label: []const u8, mod_path: []const u8, owner: ?[]const u8, entry_name: ?[]const u8) ?u32 {
    // 1. Case-insensitive exact match on full label.
    if (std.ascii.eqlIgnoreCase(q_norm, label)) return 1;

    // 2. If query specifies `Type.member`, strongly prioritize members of that same Type.
    if (q.symbol.member) |q_mem| {
        const o = owner orelse return null;
        const name = entry_name orelse return null;
        const o_base = ast.attachmentBase(o);
        if (std.ascii.eqlIgnoreCase(q.symbol.name, o_base)) {
            if (std.ascii.eqlIgnoreCase(q_mem, name)) return 2;
            const d = editDistanceIgnoreCase(q_mem, name);
            const max_d: u32 = @max(2, @as(u32, @intCast(q_mem.len)) / 2);
            if (d <= max_d) return 10 + d * 4;
            if (std.ascii.findIgnoreCase(name, q_mem) != null) return 30;
        }
        // Also allow typo in type name with exact or close member.
        const full_d = editDistanceIgnoreCase(q_norm, label);
        const max_full: u32 = @max(2, @as(u32, @intCast(q_norm.len)) / 3);
        if (full_d <= max_full) return 40 + full_d * 4;
        return null;
    }

    // 3. If query has `mod::sym`, prioritize symbols inside that module.
    if (q.symbol.module) |mp| {
        const mod_matches = std.ascii.eqlIgnoreCase(mod_path, mp) or
            (std.mem.startsWith(u8, mod_path, "std::") and std.ascii.eqlIgnoreCase(mod_path["std::".len..], mp));
        if (mod_matches and owner == null) {
            if (entry_name) |name| {
                if (std.ascii.eqlIgnoreCase(q.symbol.name, name)) return 2;
                const d = editDistanceIgnoreCase(q.symbol.name, name);
                const max_d: u32 = @max(2, @as(u32, @intCast(q.symbol.name.len)) / 2);
                if (d <= max_d) return 12 + d * 4;
                if (std.ascii.findIgnoreCase(name, q.symbol.name) != null) return 32;
            }
        }
    }

    // 4. General comparison against the tail name (for top-level symbols / modules) and full label.
    if (entry_name) |name| {
        if (owner == null) {
            if (std.ascii.eqlIgnoreCase(q.symbol.name, name)) return 5;
            if (q.symbol.name.len >= 3 and std.ascii.startsWithIgnoreCase(name, q.symbol.name)) return 25;
            const d = editDistanceIgnoreCase(q.symbol.name, name);
            const max_d: u32 = @max(1, @as(u32, @intCast(@min(q.symbol.name.len, name.len))) / 3);
            if (q.symbol.name.len >= 3 and d <= max_d) return 35 + d * 5;
        }
    } else {
        // Module candidate.
        const mod_tail = if (std.mem.lastIndexOf(u8, mod_path, "::")) |i| mod_path[i + 2 ..] else mod_path;
        if (std.ascii.eqlIgnoreCase(q.symbol.name, mod_tail)) return 4;
        const d = editDistanceIgnoreCase(q.symbol.name, mod_tail);
        if (d <= 2 and q.symbol.name.len >= 2) return 20 + d * 5;
    }

    const full_d = editDistanceIgnoreCase(q_norm, label);
    const max_full: u32 = @max(2, @as(u32, @intCast(q_norm.len)) / 3);
    if (full_d <= max_full) return 50 + full_d * 4;
    if (q_norm.len >= 4 and std.ascii.findIgnoreCase(label, q_norm) != null) return 70;
    return null;
}

fn editDistanceIgnoreCase(a: []const u8, b: []const u8) u32 {
    if (a.len == 0) return @intCast(b.len);
    if (b.len == 0) return @intCast(a.len);
    if (a.len > 64 or b.len > 64) {
        return @intCast(if (a.len > b.len) a.len - b.len else b.len - a.len);
    }
    var prev: [65]u32 = undefined;
    var curr: [65]u32 = undefined;
    for (0..b.len + 1) |j| prev[j] = @intCast(j);
    for (a, 0..) |ca, i| {
        curr[0] = @intCast(i + 1);
        const la = std.ascii.toLower(ca);
        for (b, 0..) |cb, j| {
            const cost: u32 = if (la == std.ascii.toLower(cb)) 0 else 1;
            curr[j + 1] = @min(@min(prev[j + 1] + 1, curr[j] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

// ── Unit Tests ───────────────────────────────────────────────────────────────────────────────

fn runDocTest(arena: Allocator, env: *const std.process.Environ.Map, cwd: ?[]const u8, args: []const [:0]const u8) !struct { code: u8, out: []const u8, err: []const u8 } {
    var out: Io.Writer.Allocating = .init(arena);
    var err_out: Io.Writer.Allocating = .init(arena);
    const io = std.testing.io;
    const dir = cwd orelse try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const opts = grammar.parse(arena, .doc, args, &err_out.writer) catch |err| switch (err) {
        error.BadUsage, error.MissingArgument => return .{ .code = 2, .out = out.written(), .err = err_out.written() },
        else => |e| return e,
    };
    const code = try run(arena, io, env, &out.writer, &err_out.writer, opts, dir);
    return .{ .code = code, .out = out.written(), .err = err_out.written() };
}

test "bare doc prints the overview body without frontmatter" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env: std.process.Environ.Map = .init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);

    const topics = try doc_topics.loadAll(a);
    const overview = doc_topics.overview(topics) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc_topics.findSection(overview, "rosetta-stone") != null);
    try std.testing.expect(doc_topics.findSection(overview, "standard-library") != null);
    const result = try runDocTest(a, &env, dir, &.{});
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqualStrings("", result.err);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ overview.body, "\n" }), result.out);
}

test "search joins positional words, handles invalid modes, and ranks real offline matches" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env: std.process.Environ.Map = .init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), 0);

    const sort = try runDocTest(a, &env, dir, &.{ "--search", "sorting", "array" });
    const quoted = try runDocTest(a, &env, dir, &.{ "-s", "sorting array" });
    try std.testing.expectEqual(@as(u8, 0), sort.code);
    try std.testing.expectEqualStrings("", sort.err);
    try std.testing.expectEqualStrings(sort.out, quoted.out);
    try std.testing.expect(std.mem.startsWith(u8, sort.out, "1. collections#sorting  section  Sorting\n"));
    try std.testing.expect(std.mem.indexOf(u8, sort.out, ". []T->sort  function  pub fn") != null);
    try std.testing.expect(std.mem.indexOf(u8, sort.out, "\n10. ") != null);
    try std.testing.expect(std.mem.indexOf(u8, sort.out, "\n--- collections#sorting ---\n## Sorting\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, sort.out, "}\n```\n"));

    const cases = .{
        .{ "read file", "files-and-os#reading-files", "fs::FileReader " },
        .{ "hashmap", "collections#maps", "Map " },
        .{ "dict", "collections#maps", "Map " },
        .{ "async await", "concurrency#task-groups", "" },
        .{ "use-after-move", "ownership#moves", "" },
        .{ "moved", "ownership#moves", "" },
        .{ "bisect", "collections#binary-search", "[]T.binary_search " },
        .{ "println", "stdout::print ", "" },
    };
    inline for (cases) |case| {
        const result = try runDocTest(a, &env, dir, &.{ "--search", case[0] });
        try std.testing.expectEqual(@as(u8, 0), result.code);
        try std.testing.expectEqualStrings("", result.err);
        const list = result.out[0 .. std.mem.indexOf(u8, result.out, "\n--- ") orelse result.out.len];
        try std.testing.expect(std.mem.indexOf(u8, list, ". " ++ case[1]) != null);
        if (case[2].len != 0) try std.testing.expect(std.mem.indexOf(u8, list, ". " ++ case[2]) != null);
    }
    const long = try runDocTest(a, &env, dir, &.{ "--search", "async", "await" });
    try std.testing.expect(std.mem.startsWith(u8, long.out, "1. concurrency#task-groups "));
    try std.testing.expect(std.mem.indexOf(u8, long.out, "\n--- ") == null);
    const module = try runDocTest(a, &env, dir, &.{ "--search", "std::base32" });
    try std.testing.expect(std.mem.startsWith(u8, module.out, "1. std::base32  module"));
    try std.testing.expect(std.mem.indexOf(u8, module.out, "\n--- ") == null);

    for ([_][2][]const u8{
        // The keyword finds the "Task groups" heading. Only a trailing # promotes the topic alias.
        .{ "taskgroup", "1. concurrency#task-groups  section" },
        .{ "taskgroup#", "1. concurrency  topic" },
        .{ "testing#", "1. tests  topic" },
        .{ "cli#", "1. cli  topic" },
        .{ "Map.get", "1. Map.get  function" },
        .{ "std::json::Value", "1. json::Value  enum" },
        .{ "[]T.binary_search", "1. []T.binary_search  function" },
    }) |pair| {
        const query = try a.dupeSentinel(u8, pair[0], 0);
        const result = try runDocTest(a, &env, dir, &.{ "--search", query });
        try std.testing.expectEqual(@as(u8, 0), result.code);
        try std.testing.expectStringStartsWith(result.out, pair[1]);
    }
    for ([_][:0]const u8{ "?T", "T!E" }) |query| {
        const result = try runDocTest(a, &env, dir, &.{ "--search", query });
        try std.testing.expectEqual(@as(u8, 0), result.code);
        try std.testing.expect(std.mem.indexOf(u8, result.out, ". errors#") != null);
    }
    for ([_][]const [:0]const u8{ &.{"--search"}, &.{ "-s", "  \t " } }) |args| {
        const empty = try runDocTest(a, &env, null, args);
        try std.testing.expectEqual(@as(u8, 2), empty.code);
        try std.testing.expect(std.mem.indexOfScalar(u8, empty.err, '\n') == empty.err.len - 1);
    }
    const long_word = try a.dupeSentinel(u8, &(@as([32768]u8, @splat('x'))), 0);
    for ([_][:0]const u8{ "!?...", "雪。☃", long_word }) |query| {
        const miss = try runDocTest(a, &env, dir, &.{ "-s", query });
        try std.testing.expectEqual(@as(u8, 1), miss.code);
        try std.testing.expectEqualStrings("", miss.out);
        try std.testing.expectEqualStrings("no documentation matches\n", miss.err);
    }
    for ([_][:0]const u8{ "--list", "--json", "--src" }) |flag| {
        for ([_][]const [:0]const u8{ &.{ "-s", "array", flag }, &.{ flag, "--search", "array" } }) |args| {
            const conflict = try runDocTest(a, &env, null, args);
            try std.testing.expectEqual(@as(u8, 2), conflict.code);
            try std.testing.expect(std.mem.indexOfScalar(u8, conflict.err, '\n') == conflict.err.len - 1);
        }
    }
}

test "each interface and constraint the compiler defines has a page, under std:: and bare" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env: std.process.Environ.Map = .init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), 0);
    for (api.compiler_std_interfaces) |name| {
        for ([_][]const u8{ "std::", "" }) |prefix| {
            const target = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ prefix, name }, 0);
            const found = try runDocTest(a, &env, dir, &.{target});
            std.testing.expectEqual(@as(u8, 0), found.code) catch |err| {
                std.debug.print("kova doc {s}:\n{s}\n", .{ target, found.err });
                return err;
            };
        }
    }
}

test "std has 100% doc coverage and all backticked qualified links resolve" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const mods = try loadStdEmbedded(a);
    const doc_mods = try a.alloc(api.DocModule, mods.len);
    for (mods, doc_mods) |m, *dm| dm.* = m.forCheck(true);
    const issues = try api.checkDocs(a, doc_mods);
    if (issues.len > 0) {
        for (issues) |iss| {
            const lc = iss.src.lineCol(iss.offset);
            switch (iss.kind) {
                .missing_module_doc => std.debug.print("std doc: missing module overview comment for `{s}`\n", .{iss.module}),
                .missing_doc => std.debug.print("std doc: missing doc comment for `{s}` ({s}:{d}:{d})\n", .{ iss.symbol, iss.src.name, lc.line, lc.col }),
                .broken_link => std.debug.print("std doc: broken backticked link `{s}` in `{s}` ({s}:{d}:{d})\n", .{ iss.link, iss.symbol, iss.src.name, lc.line, lc.col }),
            }
        }
        return error.TestExpectedEqual;
    }
}

test "--json carries the lexer's reserved words, span units in its order, and raw string marks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(a);
    try writeJson(a, &out.writer, &.{}, &.{});
    const syntax = (try std.json.parseFromSlice(std.json.Value, a, out.written(), .{})).value.object.get("syntax").?.object;
    const words = syntax.get("reserved_words").?.array.items;
    try std.testing.expectEqual(lexer.reserved_words.len, words.len);
    for (lexer.reserved_words, words) |w, v| try std.testing.expectEqualStrings(w, v.string);
    const units = syntax.get("span_units").?.array.items;
    try std.testing.expectEqual(lexer.span_units.len, units.len);
    for (lexer.span_units, units) |u, v| try std.testing.expectEqualStrings(u.name, v.string);
    const raw = syntax.get("raw_string").?.object;
    try std.testing.expectEqualStrings(lexer.raw_prefix, raw.get("prefix").?.string);
    try std.testing.expectEqualStrings(lexer.raw_hash, raw.get("hash").?.string);
}

test {
    if (@import("test_options").slow) _ = slow_tests;
}

/// End-to-end lookups of a second or more each: `zig build test-slow` runs them, `zig build test-units`
/// leaves them out (`build.zig`).
const slow_tests = struct {
    test "exact lookup of std modules, built-ins, Slice->[]T, #also_mut, fields, variants, and iterators" {
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var env: std.process.Environ.Map = .init(a);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const empty_dir = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), 0);

        // Bare std module `fs` and qualified `std::fs` both resolve with module doc + member summary.
        const fs_bare = try runDocTest(a, &env, empty_dir, &.{"fs"});
        const fs_qual = try runDocTest(a, &env, empty_dir, &.{"std::fs"});
        try std.testing.expectEqual(@as(u8, 0), fs_bare.code);
        try std.testing.expectEqualStrings(fs_bare.out, fs_qual.out);
        try std.testing.expect(std.mem.startsWith(u8, fs_bare.out, "module std::fs\n"));
        try std.testing.expect(std.mem.indexOf(u8, fs_bare.out, "pub struct FileReader") != null);
        try std.testing.expect(std.mem.indexOf(u8, fs_bare.out, "pub fn mkdir(") != null);

        // Built-in `[]T`, `[]T->sort`, `[]T.sort` never display `Slice<T>`.
        const slice_type = try runDocTest(a, &env, empty_dir, &.{"[]T"});
        try std.testing.expectEqual(@as(u8, 0), slice_type.code);
        try std.testing.expect(std.mem.indexOf(u8, slice_type.out, "pub builtin []T") != null);
        try std.testing.expect(std.mem.indexOf(u8, slice_type.out, "pub fn (xs: mut [](T: std::Order))->sort()") != null);
        try std.testing.expect(std.mem.indexOf(u8, slice_type.out, "pub fn (xs: mut []T)->sort_by(less: fn(T, T) bool)") != null);
        try std.testing.expect(std.mem.indexOf(u8, slice_type.out, "Slice<") == null);

        const sort_arrow = try runDocTest(a, &env, empty_dir, &.{"[]T->sort"});
        const sort_dot = try runDocTest(a, &env, empty_dir, &.{"[]T.sort"});
        try std.testing.expectEqual(@as(u8, 0), sort_arrow.code);
        try std.testing.expectEqualStrings(sort_arrow.out, sort_dot.out);
        try std.testing.expect(std.mem.indexOf(u8, sort_arrow.out, "pub fn (xs: mut [](T: std::Order))->sort()") != null);
        const sort_by = try runDocTest(a, &env, empty_dir, &.{"[]T->sort_by"});
        try std.testing.expectEqual(@as(u8, 0), sort_by.code);
        try std.testing.expect(std.mem.indexOf(u8, sort_by.out, "pub fn (xs: mut []T)->sort_by(less: fn(T, T) bool)") != null);

        const sort_concrete = try runDocTest(a, &env, empty_dir, &.{"std::[]u8->sort"});
        try std.testing.expectEqual(@as(u8, 0), sort_concrete.code);
        try std.testing.expectEqualStrings(sort_arrow.out, sort_concrete.out);

        const filled = try runDocTest(a, &env, empty_dir, &.{"[4]u8.filled"});
        try std.testing.expectEqual(@as(u8, 0), filled.code);
        try std.testing.expect(std.mem.startsWith(u8, filled.out, "std: pub fn [N]T.filled("));

        const wrap = try runDocTest(a, &env, empty_dir, &.{"u32.wrap"});
        const wrap_generic = try runDocTest(a, &env, empty_dir, &.{"u32.wrap<u64>"});
        try std.testing.expectEqual(@as(u8, 0), wrap_generic.code);
        try std.testing.expectEqualStrings(wrap.out, wrap_generic.out);

        // Built-in `List` and `List.push` (including qualified generic arguments).
        const list_push = try runDocTest(a, &env, empty_dir, &.{"List.push"});
        try std.testing.expectEqual(@as(u8, 0), list_push.code);
        try std.testing.expect(std.mem.indexOf(u8, list_push.out, "pub fn (xs: mut List<T>)->push(") != null);
        const list_qual_arg = try runDocTest(a, &env, empty_dir, &.{"List<std::fs::FileReader>.push"});
        try std.testing.expectEqual(@as(u8, 0), list_qual_arg.code);
        try std.testing.expectEqualStrings(list_push.out, list_qual_arg.out);

        // `#also_mut` shows both read and writable headers.
        const hm_at = try runDocTest(a, &env, empty_dir, &.{"HandleMap.at"});
        try std.testing.expectEqual(@as(u8, 0), hm_at.code);
        try std.testing.expect(std.mem.indexOf(u8, hm_at.out, "pub fn (m: HandleMap<T>).at(h: Handle<T>) T in m") != null);
        try std.testing.expect(std.mem.indexOf(u8, hm_at.out, "pub fn (m: mut HandleMap<T>)->at(h: Handle<T>) mut T in m") != null);

        // Qualified type + method (`fs::FileReader`, `fs::FileReader.open`).
        const reader = try runDocTest(a, &env, empty_dir, &.{"fs::FileReader"});
        try std.testing.expectEqual(@as(u8, 0), reader.code);
        try std.testing.expect(std.mem.indexOf(u8, reader.out, "pub fn FileReader.open(") != null);

        const open_fn = try runDocTest(a, &env, empty_dir, &.{"fs::FileReader.open"});
        try std.testing.expectEqual(@as(u8, 0), open_fn.code);
        try std.testing.expect(std.mem.indexOf(u8, open_fn.out, "std::fs: pub fn FileReader.open(") != null);

        // Enum variant (`Weekday.Monday`), struct field (`Cut.before`), iterator (`HandleMap.values`).
        const monday = try runDocTest(a, &env, empty_dir, &.{"Weekday.Monday"});
        try std.testing.expectEqual(@as(u8, 0), monday.code);
        try std.testing.expect(std.mem.startsWith(u8, monday.out, "std::time: Weekday: Monday\n"));

        const cut_before = try runDocTest(a, &env, empty_dir, &.{"Cut.before"});
        try std.testing.expectEqual(@as(u8, 0), cut_before.code);
        try std.testing.expect(std.mem.startsWith(u8, cut_before.out, "std: Cut: pub before: String\n"));

        const hm_values = try runDocTest(a, &env, empty_dir, &.{"HandleMap.values"});
        try std.testing.expectEqual(@as(u8, 0), hm_values.code);
        try std.testing.expect(std.mem.indexOf(u8, hm_values.out, "pub iterator (m: HandleMap<T>).values()") != null);
        try std.testing.expect(std.mem.indexOf(u8, hm_values.out, "pub iterator (m: mut HandleMap<T>)->values()") != null);
    }

    test "recover a dotted module qualifier in lookup and --src" {
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var env: std.process.Environ.Map = .init(a);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), 0);

        for ([_][2][:0]const u8{
            .{ "flags.Parser", "flags::Parser" },
            .{ "std::flags.Parser", "std::flags::Parser" },
            .{ "net.Listener", "net::Listener" },
            .{ "net.Connection", "net::Connection" },
            .{ "fs.FileReader", "fs::FileReader" },
            .{ "fs.FileWriter", "fs::FileWriter" },
            .{ "fs.RandomAccessFile", "fs::RandomAccessFile" },
        }) |pair| {
            const dotted = try runDocTest(a, &env, dir, &.{pair[0]});
            const qualified = try runDocTest(a, &env, dir, &.{pair[1]});
            try std.testing.expectEqual(@as(u8, 0), dotted.code);
            try std.testing.expectEqualStrings(qualified.out, dotted.out);
            try std.testing.expectEqualStrings("", dotted.err);
        }

        const dotted = try runDocTest(a, &env, dir, &.{ "--src", "std::time.sleep" });
        const qualified = try runDocTest(a, &env, dir, &.{ "--src", "time::sleep" });
        try std.testing.expectEqual(@as(u8, 0), dotted.code);
        try std.testing.expectEqualStrings(qualified.out, dotted.out);
        try std.testing.expectEqualStrings("", dotted.err);
    }

    test "miss exits 1 with inline search results, typo suggestions and --search hint" {
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var env: std.process.Environ.Map = .init(a);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const empty_dir = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), 0);

        const miss = try runDocTest(a, &env, empty_dir, &.{"List.psuh"});
        try std.testing.expectEqual(@as(u8, 1), miss.code);
        try std.testing.expectEqualStrings("", miss.out);
        try std.testing.expect(std.mem.indexOf(u8, miss.err, "error: `List.psuh` not found") != null);
        try std.testing.expect(std.mem.indexOf(u8, miss.err, "did you mean:") != null);
        try std.testing.expect(std.mem.indexOf(u8, miss.err, "List.push") != null);
        try std.testing.expect(std.mem.indexOf(u8, miss.err, "try: kova doc --search List.psuh") != null);

        for ([_]struct { query: [:0]const u8, target: []const u8 }{
            .{ .query = "strings#length", .target = "String.len" },
            .{ .query = "testing#", .target = "tests" },
            .{ .query = "ownership#parameter-modes", .target = "ownership#modes" },
            .{ .query = "std::LineReader", .target = "files-and-os#reading-lines" },
            .{ .query = "io::Io.within", .target = "Io.within" },
        }) |case| {
            const result = try runDocTest(a, &env, empty_dir, &.{case.query});
            try std.testing.expectEqual(@as(u8, 1), result.code);
            try std.testing.expectEqualStrings("", result.out);
            const start = std.mem.indexOf(u8, result.err, "\nsearch matches:\n") orelse return error.TestUnexpectedResult;
            var top = std.mem.splitScalar(u8, result.err[start + "\nsearch matches:\n".len ..], '\n');
            const label = try std.fmt.allocPrint(a, ". {s}  ", .{case.target});
            const found = for (0..3) |_| {
                const line = top.next() orelse break false;
                if (std.mem.indexOf(u8, line, label) != null) break true;
            } else false;
            if (!found) std.debug.print("expected {s} in the top three for {s}:\n{s}", .{ case.target, case.query, result.err });
            try std.testing.expect(found);
        }

        // Broad typo caps suggestions at 5.
        const broad = try runDocTest(a, &env, empty_dir, &.{"List.p"});
        try std.testing.expectEqual(@as(u8, 1), broad.code);
        var sug_count: usize = 0;
        var in_sugs = false;
        var lines = std.mem.splitScalar(u8, broad.err, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "did you mean:")) {
                in_sugs = true;
                continue;
            }
            if (in_sugs) {
                if (std.mem.startsWith(u8, line, "  ")) sug_count += 1 else in_sugs = false;
            }
        }
        try std.testing.expectEqual(@as(usize, 5), sug_count);

        // `--list std` and `--list` outside a package both match the embedded std API snapshot (`lib/std/API.txt`) and never print `Slice<`.
        const list_std = try runDocTest(a, &env, empty_dir, &.{ "--list", "std" });
        try std.testing.expectEqual(@as(u8, 0), list_std.code);
        try std.testing.expectEqualStrings("", list_std.err);
        try std.testing.expect(std.mem.indexOf(u8, list_std.out, "Slice<") == null);
        const api_txt = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "lib/std/API.txt", a, .unlimited);
        try std.testing.expectEqualStrings(api_txt, list_std.out);

        const list_outside_package = try runDocTest(a, &env, empty_dir, &.{"--list"});
        try std.testing.expectEqual(@as(u8, 0), list_outside_package.code);
        try std.testing.expectEqualStrings(api_txt, list_outside_package.out);

        const empty_c = try runDocTest(a, &env, null, &.{ "-C", "" });
        try std.testing.expectEqual(@as(u8, 2), empty_c.code);

        // `--src` on `#also_mut`, struct, field, variant, iterator, and module (exit 1).
        const src_also_mut = try runDocTest(a, &env, empty_dir, &.{ "--src", "HandleMap.at" });
        try std.testing.expectEqual(@as(u8, 0), src_also_mut.code);
        try std.testing.expect(std.mem.indexOf(u8, src_also_mut.out, "#also_mut\n") != null);

        const src_iter = try runDocTest(a, &env, empty_dir, &.{ "--src", "HandleMap.values" });
        try std.testing.expectEqual(@as(u8, 0), src_iter.code);
        try std.testing.expect(std.mem.indexOf(u8, src_iter.out, "pub iterator (m: HandleMap<T>).values()") != null);

        const src_mod = try runDocTest(a, &env, empty_dir, &.{ "--src", "fs" });
        try std.testing.expectEqual(@as(u8, 1), src_mod.code);
        try std.testing.expect(std.mem.indexOf(u8, src_mod.err, "is a module") != null);
    }

    test "package scoping, internal visibility, cached deps, ambiguity, uncached dep note, --src, and --json" {
        const io = std.testing.io;
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);

        // Populate a cached dependency named `json` (collides with `std::json`) with a public
        // submodule `extra` and an internal submodule `secret`.
        const dep_url = "https://example.com/json";
        const dep_hash = "b3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const cache_root = try std.fs.path.join(a, &.{ root, "cache" });
        const deps_cache = try std.fs.path.join(a, &.{ cache_root, "kova/deps" });
        const dep_dir = try deps.entry(a, deps_cache, dep_hash, dep_url);
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ dep_dir, "src/extra" }));
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ dep_dir, "src/secret" }));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "kova.toml" }), .data = "name = \"json\"\nversion = \"2.1.0\"\npublic = [\"extra\"]\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "src/json.kova" }), .data =
            \\// Third-party JSON library overview.
            \\
            \\// Parses a third-party JSON value.
            \\pub fn decode_fast(text: String) String {
            \\    return text
            \\}
            \\
            \\struct Secret {
            \\    value: u32,
            \\}
            \\
            \\pub fn (s: Secret).peek() u32 {
            \\    return s.value
            \\}
            \\
            \\pub struct Packet {
            \\    pub value: u32,
            \\}
            \\
            \\pub fn (p: Packet).peek() u32 {
            \\    return p.value
            \\}
            \\
        });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "src/extra/extra.kova" }), .data = "pub fn bonus() u32 { return 7 }\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "src/secret/secret.kova" }), .data = "pub fn hidden_dep_fn() u32 { return 9 }\n\n// unindexablecanary\npub const PROBE: u32 = 0\n" });

        // Create current package `demo` with public module `api`, internal module `internal`,
        // cached dep `json`, and uncached dep `missing_dep`.
        try tmp.dir.createDirPath(io, "pkg/src/api");
        try tmp.dir.createDirPath(io, "pkg/src/internal");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/kova.toml", .data =
            \\name = "demo"
            \\version = "0.1.0"
            \\public = ["api"]
            \\
            \\[deps]
            \\json = { git = "https://example.com/json", version = "2.1.0", hash = "b3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" }
            \\missing_dep = { git = "https://example.com/missing", version = "1.0.0", hash = "b3:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/demo.kova", .data =
            \\// Demo root module overview.
            \\
            \\// Adds two numbers.
            \\pub fn add(x: u32, y: u32) u32 {
            \\    return x + y
            \\}
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/api/api.kova", .data =
            \\// Public API module.
            \\
            \\pub struct Widget {
            \\    pub id: u32,
            \\}
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/internal/internal.kova", .data =
            \\// Internal helper module.
            \\
            \\pub fn helper() u32 {
            \\    return 42
            \\}
            \\
        });

        const pkg_path = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ root, "pkg" }), 0);
        var env: std.process.Environ.Map = .init(a);
        try env.put("XDG_CACHE_HOME", cache_root);

        // Current package internal module is visible and marked internal.
        const internal = try runDocTest(a, &env, pkg_path, &.{"demo::internal"});
        try std.testing.expectEqual(@as(u8, 0), internal.code);
        try std.testing.expect(std.mem.startsWith(u8, internal.out, "module demo::internal (internal)\n"));
        try std.testing.expect(std.mem.indexOf(u8, internal.out, "Internal helper module.") != null);
        try std.testing.expect(std.mem.indexOf(u8, internal.out, "pub fn helper() u32") != null);

        // Dep ambiguity: `json` collides with `std::json`, for both lookup and `--src`.
        const ambig = try runDocTest(a, &env, pkg_path, &.{"json"});
        try std.testing.expectEqual(@as(u8, 1), ambig.code);
        try std.testing.expectEqualStrings("", ambig.out);
        try std.testing.expect(std.mem.indexOf(u8, ambig.err, "kova doc std::json") != null);
        try std.testing.expect(std.mem.indexOf(u8, ambig.err, "kova doc pkg:json") != null);

        const ambig_src = try runDocTest(a, &env, pkg_path, &.{ "--src", "json" });
        try std.testing.expectEqual(@as(u8, 1), ambig_src.code);
        try std.testing.expect(std.mem.indexOf(u8, ambig_src.err, "kova doc --src std::json") != null);
        try std.testing.expect(std.mem.indexOf(u8, ambig_src.err, "kova doc --src pkg:json") != null);

        // Disambiguated `pkg:json` and `std::json` both succeed.
        const pkg_json = try runDocTest(a, &env, pkg_path, &.{"pkg:json"});
        try std.testing.expectEqual(@as(u8, 0), pkg_json.code);
        try std.testing.expect(std.mem.indexOf(u8, pkg_json.out, "Third-party JSON library overview.") != null);
        try std.testing.expect(std.mem.indexOf(u8, pkg_json.out, "pub fn decode_fast(text: String) String") != null);

        const dep_miss = try runDocTest(a, &env, pkg_path, &.{"json::decode_fas"});
        try std.testing.expectEqual(@as(u8, 1), dep_miss.code);
        try std.testing.expectEqualStrings("", dep_miss.out);
        try std.testing.expect(std.mem.indexOf(u8, dep_miss.err, "\nsearch matches:\n1. pkg:json::decode_fast  function") != null);

        const std_json = try runDocTest(a, &env, pkg_path, &.{"std::json"});
        try std.testing.expectEqual(@as(u8, 0), std_json.code);
        try std.testing.expect(std.mem.startsWith(u8, std_json.out, "module std::json\n"));

        // Dep's `public` submodule is visible, internal submodule is hidden!
        const dep_extra = try runDocTest(a, &env, pkg_path, &.{"json::extra"});
        try std.testing.expectEqual(@as(u8, 0), dep_extra.code);
        try std.testing.expect(std.mem.indexOf(u8, dep_extra.out, "pub fn bonus() u32") != null);

        const dep_secret = try runDocTest(a, &env, pkg_path, &.{"json::secret"});
        try std.testing.expectEqual(@as(u8, 1), dep_secret.code);

        // Search reuses the same scoping, including package-internal modules and cached deps.
        const searches = .{
            .{ "Widget", "pkg:demo::api::Widget  struct" },
            .{ "helper", "pkg:demo::internal::helper  function (internal)" },
            .{ "decode_fast", "pkg:json::decode_fast  function" },
            .{ "bonus", "pkg:json::extra::bonus  function" },
        };
        inline for (searches) |pair| {
            const result = try runDocTest(a, &env, pkg_path, &.{ "--search", pair[0] });
            try std.testing.expectEqual(@as(u8, 0), result.code);
            try std.testing.expect(std.mem.indexOf(u8, result.out, ". " ++ pair[1]) != null);
            try std.testing.expect(std.mem.indexOf(u8, result.err, "missing_dep") != null);
        }
        const hidden = try runDocTest(a, &env, pkg_path, &.{ "--search", "unindexablecanary" });
        try std.testing.expectEqual(@as(u8, 1), hidden.code);
        try std.testing.expectEqualStrings("", hidden.out);

        // Uncached dep fails offline with `kova check` suggestion; unrelated misses note uncached deps.
        const uncached_res = try runDocTest(a, &env, pkg_path, &.{"missing_dep"});
        try std.testing.expectEqual(@as(u8, 1), uncached_res.code);
        try std.testing.expect(std.mem.indexOf(u8, uncached_res.err, "not in the local cache") != null);
        try std.testing.expect(std.mem.indexOf(u8, uncached_res.err, "kova check") != null);

        const miss_with_uncached = try runDocTest(a, &env, pkg_path, &.{"no_such_symbol_xyz"});
        try std.testing.expectEqual(@as(u8, 1), miss_with_uncached.code);
        try std.testing.expect(std.mem.indexOf(u8, miss_with_uncached.err, "note: dependency `missing_dep`") != null);

        // `--list` lists the package and does not accept a folder argument.
        const list_pkg = try runDocTest(a, &env, pkg_path, &.{"--list"});
        try std.testing.expectEqual(@as(u8, 0), list_pkg.code);
        try std.testing.expect(std.mem.indexOf(u8, list_pkg.out, "demo: pub fn add(x: u32, y: u32) u32") != null);

        // `--src` prints leading doc comment + full declaration + body.
        const src_res = try runDocTest(a, &env, pkg_path, &.{ "--src", "demo::add" });
        try std.testing.expectEqual(@as(u8, 0), src_res.code);
        try std.testing.expectEqualStrings(
            \\// src/demo.kova:4
            \\// Adds two numbers.
            \\pub fn add(x: u32, y: u32) u32 {
            \\    return x + y
            \\}
            \\
        , src_res.out);

        // JSON exports the workspace, including cached public dependency modules.
        const ws_json = try runDocTest(a, &env, pkg_path, &.{"--json"});
        try std.testing.expectEqual(@as(u8, 0), ws_json.code);
        const parsed_ws = try std.json.parseFromSlice(std.json.Value, a, ws_json.out, .{});
        try std.testing.expectEqual(@as(i64, 1), parsed_ws.value.object.get("version").?.integer);
        const ws_mods = parsed_ws.value.object.get("modules").?.array.items;
        var saw_std = false;
        var saw_dep_extra = false;
        var saw_dep_secret = false;
        var saw_dep_peek = false;
        var saw_writable = false;
        for (ws_mods) |m_val| {
            const m_name = m_val.object.get("module").?.string;
            if (std.mem.eql(u8, m_name, "std")) {
                saw_std = true;
                for (m_val.object.get("entries").?.array.items) |e_val| {
                    if (std.mem.eql(u8, e_val.object.get("qualified_name").?.string, "HandleMap.at")) {
                        const w = e_val.object.get("writable").?;
                        if (w == .string and std.mem.indexOf(u8, w.string, "->at(") != null) saw_writable = true;
                    }
                }
            }
            if (std.mem.eql(u8, m_name, "json")) {
                for (m_val.object.get("entries").?.array.items) |e_val| {
                    const name = e_val.object.get("qualified_name").?.string;
                    try std.testing.expect(!std.mem.startsWith(u8, name, "Secret."));
                    if (std.mem.eql(u8, name, "Packet.peek")) saw_dep_peek = true;
                }
            }
            if (std.mem.eql(u8, m_name, "json::extra")) saw_dep_extra = true;
            if (std.mem.eql(u8, m_name, "json::secret")) saw_dep_secret = true;
        }
        try std.testing.expect(saw_std);
        try std.testing.expect(saw_dep_extra);
        try std.testing.expect(!saw_dep_secret);
        try std.testing.expect(saw_dep_peek);
        try std.testing.expect(saw_writable);
    }

    test "embedded topics: topic & topic#section lookup, bad section, ambiguity, --json, and suggestions" {
        const io = std.testing.io;
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var env: std.process.Environ.Map = .init(a);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        const empty_dir = try a.dupeSentinel(u8, root, 0);

        // Exact topic lookup: bare `ownership` and disambiguated `topic:ownership`.
        const own_bare = try runDocTest(a, &env, empty_dir, &.{"ownership"});
        const own_pref = try runDocTest(a, &env, empty_dir, &.{"topic:ownership"});
        try std.testing.expectEqual(@as(u8, 0), own_bare.code);
        try std.testing.expectEqualStrings("", own_bare.err);
        try std.testing.expectEqualStrings(own_bare.out, own_pref.out);
        try std.testing.expect(std.mem.startsWith(u8, own_bare.out, "# Ownership and Views\n"));
        try std.testing.expect(std.mem.indexOf(u8, own_bare.out, "aliases:") == null);

        // Exact topic#section lookup: `ownership#views`, `topic:ownership#views`, `collections#sorting`.
        const sec_bare = try runDocTest(a, &env, empty_dir, &.{"ownership#views"});
        const sec_pref = try runDocTest(a, &env, empty_dir, &.{"topic:ownership#views"});
        try std.testing.expectEqual(@as(u8, 0), sec_bare.code);
        try std.testing.expectEqualStrings(sec_bare.out, sec_pref.out);
        try std.testing.expect(std.mem.startsWith(u8, sec_bare.out, "## Views\n"));
        try std.testing.expect(std.mem.indexOf(u8, sec_bare.out, "first_word") != null);
        try std.testing.expect(std.mem.indexOf(u8, sec_bare.out, "## Cleanup") == null);

        const sort_sec = try runDocTest(a, &env, empty_dir, &.{"collections#sorting"});
        try std.testing.expectEqual(@as(u8, 0), sort_sec.code);
        try std.testing.expect(std.mem.startsWith(u8, sort_sec.out, "## Sorting\n"));

        const cli = try runDocTest(a, &env, empty_dir, &.{"cli"});
        const empty_section = try runDocTest(a, &env, empty_dir, &.{"cli#"});
        try std.testing.expectEqual(@as(u8, 0), empty_section.code);
        try std.testing.expectEqualStrings(cli.out, empty_section.out);
        try std.testing.expectEqualStrings("", empty_section.err);

        // A section miss uses the same bounded suggestions and search hint as any exact miss.
        const bad_sec = try runDocTest(a, &env, empty_dir, &.{"ownership#viwes"});
        try std.testing.expectEqual(@as(u8, 1), bad_sec.code);
        try std.testing.expectEqualStrings("", bad_sec.out);
        try std.testing.expect(std.mem.indexOf(u8, bad_sec.err, "  ownership#views\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, bad_sec.err, "try: kova doc --search ownership#viwes") != null);

        // `--src` on a topic exits 1 with clear message.
        const src_topic = try runDocTest(a, &env, empty_dir, &.{ "--src", "ownership" });
        try std.testing.expectEqual(@as(u8, 1), src_topic.code);
        try std.testing.expect(std.mem.indexOf(u8, src_topic.err, "documentation topic") != null);

        // Bare IDs resolve to guides; the std short names still resolve to API docs.
        const topic_and_module_targets = .{
            .{ "http-tls", "# HTTP and TLS\n" },
            .{ "tests", "# Tests and Simulation\n" },
            .{ "http", "module std::http\n" },
            .{ "testing", "module std::testing\n" },
        };
        inline for (topic_and_module_targets) |pair| {
            const result = try runDocTest(a, &env, empty_dir, &.{pair[0]});
            try std.testing.expectEqual(@as(u8, 0), result.code);
            try std.testing.expect(std.mem.startsWith(u8, result.out, pair[1]));
        }

        // Package module colliding with a topic id (`errors`) fails loudly with `topic:errors` vs `pkg:errors`.
        try tmp.dir.createDirPath(io, "pkg_err/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg_err/kova.toml", .data = "name = \"errors\"\nversion = \"0.1.0\"\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg_err/src/errors.kova", .data =
            \\// Custom errors package.
            \\pub fn boom() u32 { return 1 }
            \\
        });
        const pkg_err_path = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ root, "pkg_err" }), 0);

        const ambig_pkg = try runDocTest(a, &env, pkg_err_path, &.{"errors"});
        try std.testing.expectEqual(@as(u8, 1), ambig_pkg.code);
        try std.testing.expect(std.mem.indexOf(u8, ambig_pkg.err, "kova doc topic:errors") != null);
        try std.testing.expect(std.mem.indexOf(u8, ambig_pkg.err, "kova doc pkg:errors") != null);

        const pkg_err_res = try runDocTest(a, &env, pkg_err_path, &.{"pkg:errors"});
        try std.testing.expectEqual(@as(u8, 0), pkg_err_res.code);
        try std.testing.expect(std.mem.startsWith(u8, pkg_err_res.out, "module errors\n"));

        const topic_err_res = try runDocTest(a, &env, pkg_err_path, &.{"topic:errors"});
        try std.testing.expectEqual(@as(u8, 0), topic_err_res.code);
        try std.testing.expect(std.mem.startsWith(u8, topic_err_res.out, "# Errors, Optionals and Panics\n"));

        // `--json` and `--json std` export topics with full metadata, sections, and body alongside modules.
        const json_ws = try runDocTest(a, &env, empty_dir, &.{"--json"});
        try std.testing.expectEqual(@as(u8, 0), json_ws.code);
        const json_std = try runDocTest(a, &env, null, &.{ "--json", "std" });
        try std.testing.expectEqual(@as(u8, 0), json_std.code);
        try std.testing.expectEqualStrings(json_ws.out, json_std.out);
        const parsed_ws = try std.json.parseFromSlice(std.json.Value, a, json_ws.out, .{});
        const ws_obj = parsed_ws.value.object;
        const topics_arr = ws_obj.get("topics").?.array.items;
        try std.testing.expect(topics_arr.len >= 18);
        try std.testing.expect(ws_obj.get("modules").?.array.items.len > 0);
        var saw_ownership_topic = false;
        for (topics_arr) |t_val| {
            const tobj = t_val.object;
            if (std.mem.eql(u8, tobj.get("id").?.string, "ownership")) {
                saw_ownership_topic = true;
                try std.testing.expectEqualStrings("Ownership and Views", tobj.get("title").?.string);
                try std.testing.expectEqualStrings("language", tobj.get("section").?.string);
                try std.testing.expect(tobj.get("summary").?.string.len > 0);
                try std.testing.expect(tobj.get("aliases").?.array.items.len > 0);
                try std.testing.expect(std.mem.startsWith(u8, tobj.get("body").?.string, "# Ownership and Views\n"));
                var saw_views_sec = false;
                for (tobj.get("sections").?.array.items) |s_val| {
                    const sobj = s_val.object;
                    if (std.mem.eql(u8, sobj.get("slug").?.string, "views")) {
                        saw_views_sec = true;
                        try std.testing.expectEqualStrings("Views", sobj.get("heading").?.string);
                        try std.testing.expect(std.mem.indexOf(u8, sobj.get("body").?.string, "first_word") != null);
                    }
                }
                try std.testing.expect(saw_views_sec);
            }
        }
        try std.testing.expect(saw_ownership_topic);

        // "Did you mean" suggestions include topics, aliases, and topic#sections.
        const typo_topic = try runDocTest(a, &env, empty_dir, &.{"ownrship"});
        try std.testing.expectEqual(@as(u8, 1), typo_topic.code);
        try std.testing.expect(std.mem.indexOf(u8, typo_topic.err, "  ownership\n") != null);

        const alias_miss = try runDocTest(a, &env, empty_dir, &.{"borrow"});
        try std.testing.expectEqual(@as(u8, 1), alias_miss.code);
        try std.testing.expect(std.mem.indexOf(u8, alias_miss.err, "  ownership\n") != null);

        const section_miss = try runDocTest(a, &env, empty_dir, &.{"sorting"});
        try std.testing.expectEqual(@as(u8, 1), section_miss.code);
        try std.testing.expect(std.mem.indexOf(u8, section_miss.err, "  collections#sorting\n") != null);

        const typo_topic_sec = try runDocTest(a, &env, empty_dir, &.{"ownrship#views"});
        try std.testing.expectEqual(@as(u8, 1), typo_topic_sec.code);
        try std.testing.expect(std.mem.indexOf(u8, typo_topic_sec.err, "  ownership#views\n") != null);
    }

    test "kova doc finds compiler-provided stubs in std" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var env: std.process.Environ.Map = .init(a);

        const cases = [_]struct { [:0]const u8, []const u8 }{
            .{ "u32.wrap", "pub fn u32.wrap<T: std::Integer>(x: T) u32" },
            .{ "u32.checked", "pub fn u32.checked<T: std::Number>(x: T) ?u32" },
            .{ "f64.to_bits", "pub fn f64.to_bits(x: f64) u64" },
            .{ "f64.from_bits", "pub fn f64.from_bits(n: u64) f64" },
            .{ "i32.from_little_endian", "pub fn i32.from_little_endian(bytes: []u8) i32" },
            .{ "String.from", "pub fn String.from(bytes: own List<u8>) String" },
            .{ "String.over", "pub fn String.over(bytes: []u8) String in bytes" },
            .{ "String.len", "pub fn (s: String).len() usize" },
            .{ "[N]T.filled", "pub fn [N]T.filled(x: T) [N]T" },
            .{ "ptr::read", "pub fn read<T>(p: Ptr<T>) T" },
            .{ "ptr::of", "pub fn of<T>(place: T) Ptr<T>" },
            .{ "ptr::cast", "pub fn cast<T, U>(p: Ptr<T>) Ptr<U>" },
            .{ "mask32x8.select", "pub fn (m: mask32x8).select<V: std::Vector>(a: V, b: V) V" },
        };
        for (cases) |c| {
            const res = try runDocTest(a, &env, null, &.{c[0]});
            try std.testing.expectEqual(@as(u8, 0), res.code);
            try std.testing.expect(std.mem.indexOf(u8, res.out, c[1]) != null);
        }
        const source = try runDocTest(a, &env, null, &.{ "--src", "[N]T.filled" });
        try std.testing.expectEqual(@as(u8, 0), source.code);
        try std.testing.expect(std.mem.endsWith(u8, source.out, "#compiler\npub fn [N]T.filled(x: T) [N]T\n"));
    }

    test "--src on compiler-written methods: full path, private hand-written, mixed ambiguity, mark errors, and cached deps" {
        const io = std.testing.io;
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);

        // Written methods, full-path std::serde, private hand-written methods, and broken marks.
        try tmp.dir.createDirPath(io, "example/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "example/kova.toml", .data = "name = \"example\"\nversion = \"0.1.0\"\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "example/src/types.kova", .data =
            \\import std
            \\
            \\struct Solo implements std::serde::Serialize, std::serde::Deserialize {
            \\    id: u64 #key("id"),
            \\}
            \\
            \\struct Secret implements std::serde::Serialize {
            \\    raw: u64,
            \\}
            \\
            \\// Private hand-written serializer.
            \\fn (v: Secret).serialize(s: mut std::serde::Serializer) !std::serde::SerializeError {
            \\    try s->write_uint(v.raw)
            \\}
            \\
            \\struct Broken implements std::serde::Serialize {
            \\    missing: u64,
            \\}
            \\
            \\struct BrokenDefault implements std::serde::Deserialize {
            \\    id: u64 = true #key("id"),
            \\}
            \\
        });
        const example_path = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ root, "example" }), 0);
        var env: std.process.Environ.Map = .init(a);

        const solo_ser = try runDocTest(a, &env, example_path, &.{ "--src", "Solo.serialize" });
        try std.testing.expectEqualStrings("", solo_ser.err);
        try std.testing.expectEqual(@as(u8, 0), solo_ser.code);
        try std.testing.expect(std.mem.startsWith(u8, solo_ser.out, "// written by kova from src/types.kova:3\n"));
        try std.testing.expect(std.mem.indexOf(u8, solo_ser.out, "try serde::write_field(mut s, \"id\", v.id)") != null);

        const topic_scoped = try runDocTest(a, &env, example_path, &.{ "--src", "topic:Solo.serialize" });
        try std.testing.expectEqual(@as(u8, 1), topic_scoped.code);
        try std.testing.expectEqualStrings("", topic_scoped.out);

        const solo_de = try runDocTest(a, &env, example_path, &.{ "--src", "Solo.deserialize" });
        try std.testing.expectEqual(@as(u8, 0), solo_de.code);
        try std.testing.expect(std.mem.indexOf(u8, solo_de.out, "fn Solo.deserialize(") != null);

        const secret_ser = try runDocTest(a, &env, example_path, &.{ "--src", "Secret.serialize" });
        try std.testing.expectEqual(@as(u8, 0), secret_ser.code);
        try std.testing.expect(std.mem.startsWith(u8, secret_ser.out, "// src/types.kova:12\n"));
        try std.testing.expect(std.mem.indexOf(u8, secret_ser.out, "// Private hand-written serializer.") != null);
        try std.testing.expect(std.mem.indexOf(u8, secret_ser.out, "try s->write_uint(v.raw)") != null);

        const broken_ser = try runDocTest(a, &env, example_path, &.{ "--src", "Broken.serialize" });
        try std.testing.expectEqual(@as(u8, 1), broken_ser.code);
        try std.testing.expectEqualStrings("", broken_ser.out);
        try std.testing.expect(std.mem.indexOf(u8, broken_ser.err, "error[missing-key]") != null);

        const broken_default = try runDocTest(a, &env, example_path, &.{ "--src", "BrokenDefault.deserialize" });
        try std.testing.expectEqual(@as(u8, 1), broken_default.code);
        try std.testing.expectEqualStrings("", broken_default.out);
        try std.testing.expect(std.mem.indexOf(u8, broken_default.err, "id: u64 = true") != null);
        try std.testing.expect(std.mem.indexOf(u8, broken_default.err, "error[missing-key]") == null);

        // 2. Mixed ambiguity (hand-written in one module, compiler-written in another) + cached dep visibility.
        const dep_url = "https://example.com/wirelib";
        const dep_hash = "b3:1111111111111111111111111111111111111111111111111111111111111111";
        const cache_root = try std.fs.path.join(a, &.{ root, "cache" });
        const deps_cache = try std.fs.path.join(a, &.{ cache_root, "kova/deps" });
        const dep_dir = try deps.entry(a, deps_cache, dep_hash, dep_url);
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ dep_dir, "src/secret" }));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "kova.toml" }), .data = "name = \"wirelib\"\nversion = \"1.0.0\"\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "src/wirelib.kova" }), .data =
            \\import std::serde
            \\
            \\pub struct Packet implements serde::Serialize {
            \\    pub seq: u32 #key("seq"),
            \\}
            \\
        });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dep_dir, "src/secret/secret.kova" }), .data =
            \\import std::serde
            \\
            \\pub struct Hidden implements serde::Serialize {
            \\    pub seq: u32 #key("seq"),
            \\}
            \\
        });

        try tmp.dir.createDirPath(io, "app/src/auto");
        try tmp.dir.createDirPath(io, "app/src/hand");
        try tmp.dir.createDirPath(io, "app/src/json");
        try tmp.dir.writeFile(io, .{ .sub_path = "app/src/json/json.kova", .data =
            \\import std::serde
            \\
            \\pub struct Value implements serde::Serialize {
            \\    pub id: u32 #key("id"),
            \\}
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "app/kova.toml", .data =
            \\name = "app"
            \\version = "0.1.0"
            \\
            \\[deps]
            \\wirelib = { git = "https://example.com/wirelib", version = "1.0.0", hash = "b3:1111111111111111111111111111111111111111111111111111111111111111" }
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "app/src/auto/auto.kova", .data =
            \\import std::serde
            \\
            \\pub struct Clash implements serde::Serialize {
            \\    pub id: u32 #key("id"),
            \\}
            \\
        });
        try tmp.dir.writeFile(io, .{ .sub_path = "app/src/hand/hand.kova", .data =
            \\import std::serde
            \\
            \\pub struct Clash implements serde::Serialize {
            \\    pub id: u32,
            \\}
            \\
            \\pub fn (v: Clash).serialize(s: mut serde::Serializer) !serde::SerializeError {
            \\    try s->write_uint(u64(v.id))
            \\}
            \\
        });
        const app_path = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ root, "app" }), 0);
        try env.put("XDG_CACHE_HOME", cache_root);

        const clash = try runDocTest(a, &env, app_path, &.{ "--src", "Clash.serialize" });
        try std.testing.expectEqual(@as(u8, 1), clash.code);
        try std.testing.expectEqualStrings("", clash.out);
        try std.testing.expect(std.mem.indexOf(u8, clash.err, "kova doc --src app::hand::Clash.serialize") != null);
        try std.testing.expect(std.mem.indexOf(u8, clash.err, "kova doc --src app::auto::Clash.serialize") != null);

        // Disambiguated hand-written and compiler-written both succeed.
        const clash_hand = try runDocTest(a, &env, app_path, &.{ "--src", "hand::Clash.serialize" });
        try std.testing.expectEqual(@as(u8, 0), clash_hand.code);
        try std.testing.expect(std.mem.indexOf(u8, clash_hand.out, "try s->write_uint(u64(v.id))") != null);

        const clash_auto = try runDocTest(a, &env, app_path, &.{ "--src", "auto::Clash.serialize" });
        try std.testing.expectEqual(@as(u8, 0), clash_auto.code);
        try std.testing.expect(std.mem.startsWith(u8, clash_auto.out, "// written by kova from src/auto/auto.kova:3\n"));

        // A std shorthand doesn't hide a compiler-written method of a local submodule.
        const clash_std = try runDocTest(a, &env, app_path, &.{ "--src", "json::Value.serialize" });
        try std.testing.expectEqual(@as(u8, 1), clash_std.code);
        try std.testing.expectEqualStrings("", clash_std.out);
        try std.testing.expect(std.mem.indexOf(u8, clash_std.err, "kova doc --src std::json::Value.serialize") != null);
        try std.testing.expect(std.mem.indexOf(u8, clash_std.err, "kova doc --src app::json::Value.serialize") != null);

        // Cached dep public wire type is visible; internal submodule wire type is hidden.
        const dep_pub = try runDocTest(a, &env, app_path, &.{ "--src", "wirelib::Packet.serialize" });
        try std.testing.expectEqual(@as(u8, 0), dep_pub.code);
        try std.testing.expect(std.mem.indexOf(u8, dep_pub.out, "try serde::write_field(mut s, \"seq\", v.seq)") != null);

        const dep_hidden = try runDocTest(a, &env, app_path, &.{ "--src", "wirelib::secret::Hidden.serialize" });
        try std.testing.expectEqual(@as(u8, 1), dep_hidden.code);
    }
};
