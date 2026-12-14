//! Types as written: resolving a written type, its arguments and lengths; unknown and private
//! types.

const Infos = @import("tables.zig").Infos;
const allInfos = @import("tables.zig").allInfos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const cWritten = @import("c_names.zig").written;
const c_structs = @import("c_structs.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const lexer = @import("../lexer.zig");
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const report = @import("../checker.zig").report;
const canImport = @import("declarations.zig").canImport;
const capabilityMode = @import("declarations.zig").capabilityMode;
const secondIoMessage = @import("declarations.zig").secondIoMessage;
const isRandomModule = @import("habits/io.zig").isRandomModule;
const isTestIoHabit = @import("habits/io.zig").isTestIoHabit;
const randomName = @import("habits/io.zig").randomName;
const streamHabit = @import("habits/io.zig").streamHabit;
const isDraftHabit = @import("habits/io.zig").isDraftHabit;
const draft_what = @import("habits/io.zig").draft_what;
const test_io_fix = @import("habits/io.zig").test_io_fix;
const NetHabit = @import("habits/net.zig").NetHabit;
const TlsHabit = @import("habits/tls.zig").TlsHabit;
const renamedCryptoType = @import("habits/crypto.zig").renamedType;
const movedX509Type = @import("habits/crypto.zig").movedType;
const Capability = @import("types.zig").Capability;
const stdOnlyOf = @import("types.zig").stdOnlyOf;
const type_habits = @import("habits/types.zig");
const nearModuleTypes = @import("habits/types.zig").nearModuleTypes;
const nearStdTypes = @import("habits/types.zig").nearStdTypes;
const cTypedefArgument = @import("helpers.zig").cTypedefArgument;
const isArrayType = @import("helpers.zig").isArrayType;
const isOneOf = @import("helpers.zig").isOneOf;
const missing_std_message = @import("helpers.zig").missing_std_message;
const Nearest = @import("helpers.zig").Nearest;
const StdIface = @import("interfaces.zig").StdIface;
const numeric = @import("numeric.zig");
const anyOf = @import("interfaces.zig").anyOf;
const stdUnmetFix = @import("interfaces.zig").stdUnmetFix;
const unmetFixIn = @import("interfaces.zig").unmetFixIn;
const FileScope = @import("tables.zig").FileScope;
const Modules = @import("tables.zig").Modules;
const Scoped = @import("tables.zig").Scoped;
const lastName = @import("tables.zig").lastName;
const ofDep = @import("tables.zig").ofDep;
const sameModule = @import("tables.zig").sameModule;
const seesOwn = @import("tables.zig").seesOwn;
const TypeInfo = @import("types.zig").TypeInfo;
const Types = @import("types.zig").Types;
const TypeSite = @import("types.zig").TypeSite;
pub const TypeText = @import("types.zig").TypeText;
const Signature = @import("tables.zig").Signature;
const namedIn = @import("types.zig").namedIn;
const resultSpelling = @import("types.zig").resultSpelling;
const slice_decl = @import("types.zig").slice_decl;
const typeIndex = @import("types.zig").typeIndex;
const typeNameIn = @import("types.zig").typeNameIn;
const functionName = @import("types.zig").functionName;
const viewTypeIn = @import("views.zig").viewTypeIn;

/// The name a type declared as `name` in `src` is known by: in `std`'s root module, its
/// name in `std`, as `std::Handle`, or a built-in container's bare name, as `List`; a
/// built-in type's, as `u32` that `std/string.kova` attaches `parse` to, bare; in
/// another module than the package's root, its name after the module's last name, as
/// `text::Word`.
pub fn declaredName(arena: Allocator, src: *const diag.Source, name: []const u8) ![]const u8 {
    if (!src.in_std) return if (src.root) name else std.fmt.allocPrint(arena, "{s}::{s}", .{ lastName(src.module), name });
    // A type no module declares, as `f32x8` that `std::vectors` attaches functions to, is
    // bare in every module.
    if (Type.fromName(name) != null) return name;
    // A module of `std` other than its root names its types as a package's module does:
    // `fs::FileReader`.
    if (!std.mem.eql(u8, src.module, "std")) return std.fmt.allocPrint(arena, "{s}::{s}", .{ lastName(src.module), name });
    // A slice is written `[]T`, never by the name of its struct.
    if (std.mem.startsWith(u8, name, "Slice<") and std.mem.endsWith(u8, name, ">")) return std.fmt.allocPrint(arena, "[]{s}", .{name["Slice<".len .. name.len - 1]});
    if (isBuiltinName(name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len])) return name;
    return std.fmt.allocPrint(arena, "std::{s}", .{name});
}

/// `full`, the name `declaredName` gives what the file `decl` declares, as the file `reader`
/// writes it: bare in a file of the declaration's own module, as `Point` of `geo::Point` in
/// `geo`, `full` elsewhere and where `reader` is null. Each name in an error is spelled so as
/// the error is made, for the file it is reported in.
pub fn spelledIn(reader: ?*const diag.Source, decl: *const diag.Source, full: []const u8) []const u8 {
    const r = reader orelse return full;
    if (decl.root or decl.in_std or !sameModule(r, decl)) return full;
    const last = lastName(decl.module);
    if (full.len > last.len + 2 and std.mem.startsWith(u8, full, last) and std.mem.startsWith(u8, full[last.len..], "::")) return full[last.len + 2 ..];
    return full;
}

/// The name of `x`, as a `TypeInfo` or a `Signature`, as its own module writes it, where
/// its declaration's errors are (see `spelledIn`).
pub fn ownName(x: anytype) []const u8 {
    return spelledIn(x.src, x.src, x.name);
}

/// The language's own containers, written bare in every file with no import; no module
/// declares a type of one of these names (design/modules.md, Names, calls and modules). `String` is the compiler's,
/// `List`, `Map` and `Set` are `std`'s source.
const builtin_names = [_][]const u8{ "String", "List", "Map", "Set" };

pub fn isBuiltinName(name: []const u8) bool {
    for (builtin_names) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

/// Whether `name` is a built-in raw pointer type's, `Ptr` or `AnyPtr`, which no module
/// declares either, the compiler's own (design/modules.md, Names, calls and modules).
pub fn isPointerName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Ptr") or std.mem.eql(u8, name, "AnyPtr");
}

/// `text`, a type as written, with each built-in container named through `std` bare:
/// `List<u32>` for `std::List<u32>`.
fn bareBuiltins(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "std::") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const at_name = i == 0 or !(std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_' or text[i - 1] == ':');
        if (at_name and std.mem.startsWith(u8, text[i..], "std::")) {
            var end = i + "std::".len;
            while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
            if (isBuiltinName(text[i + "std::".len .. end])) {
                try out.appendSlice(arena, text[i + "std::".len .. end]);
                i = end;
                continue;
            }
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

/// Speculative inference needs the same types, but not searches for name fixes.
const NameDiagnostics = enum { all, import_reported, speculative };

/// The type a name with a module names, or `String`, or null for another name without one,
/// and for a type a module's source declares, as `std::HandleMap` or `text::Word`, which `types`
/// holds and the caller finds there. `std::List`, a built-in container named through
/// `std` or its alias, is reported (`builtin-path`). A bare `List` a module declares is
/// `.err` there. A `std::` name needs `import std` in the file, and
/// `text::Word` the import of `text`; a missing one is reported first, when
/// `diagnostics` is `.all`, and the name still resolves: the import is the fix, and every check
/// after it, a habit's fix included, sees the type it will be. `.err` after any other error.
pub fn moduleType(diags: *diag.List, file: *const FileScope, name: ast.Name, diagnostics: NameDiagnostics, types: *const @import("tables.zig").Names, infos: Infos) !?Type {
    const report_missing = diagnostics == .all;
    const src = file.src;
    var buf: [16]u8 = undefined;
    const std_iface = StdIface.of(name.text) orelse resolved: {
        const i = typeIndex(types, file, name.text) orelse break :resolved null;
        break :resolved if (infoAt(infos, i).src.in_std) StdIface.of(infoAt(infos, i).name) else null;
    };
    if (std_iface) |bound| switch (bound) {
        .eq, .ord, .hash, .clone => {
            const import_std = try file.importIt(diags.arena, Modules.root);
            const message = try diags.print("`{s}` is a constraint, not a type: it grants {s} to a type parameter, not to an interface value", .{ bound.name(), bound.grants() });
            const fix = try diags.print("write the concrete type if it is known; if two parameters must share a type, put the bound on their shared type parameter, as in `fn f<T: {s}>(_: T, _: T)`{s}", .{ bound.name(), import_std });
            try report(diags, src, name.start, "constraint-type", message, fix);
            return .err;
        },
        .format, .any_thread => {},
    };
    const k = std.mem.indexOf(u8, name.text, "::") orelse {
        if (!isBuiltinName(name.text)) return null;
        // A module's own `List` has had its error (`builtin-name`): the bare name is neither
        // that type nor the built-in one, so nothing written with it reports more.
        const builtin = types.get(std.fmt.bufPrint(&buf, "std::{s}", .{name.text}) catch unreachable);
        if (typeIndex(types, file, name.text)) |i| return if (i == builtin) null else .err;
        if (std.mem.eql(u8, name.text, "String")) return .string;
        return null;
    };
    const head = name.text[0..k];
    if (file.rejectedImport(head)) |bad| if (bad.handles_uses) return .err;
    // `x: std::Float`: a numeric constraint is no interface, whose value would have no
    // arithmetic (design/expressions.md, Numeric constraints).
    if (@import("numeric.zig").Numeric.of(name.text) != null) {
        try report(diags, src, name.start, "numeric-type", try diags.print("`{s}` is a numeric constraint, not a type: it constrains a type parameter, as an interface value would have no arithmetic", .{name.text}), try diags.print("declare a type parameter constrained by it, as `<T: {s}>` after the name of the function or the struct, and write `T` here", .{name.text}));
        return .err;
    }
    // `x: std::FloatVector`: `std::simd`'s constraints are no types, and no function of a
    // program is generic over them (`std-constraint`). `std::Vector` is C++'s list, whose
    // fix writes `List`.
    if (@import("vectors.zig").Lanes.of(name.text)) |l| if (l != .vector) {
        try report(diags, src, name.start, "std-constraint", try diags.print("`{s}` is `std`'s own constraint, for the functions of `std::simd`, not a type", .{name.text}), "write one vector type, as `f32x8`");
        return .err;
    };
    // `std::List`: a built-in container is written bare. The one it means is checked on.
    if (file.stdBuiltin(name.text)) |bare| {
        try builtinPath(diags, src, name.start, bare);
        if (std.mem.eql(u8, bare, "String")) return .string;
        return if (types.get(std.fmt.bufPrint(&buf, "std::{s}", .{bare}) catch unreachable) != null) null else .err;
    }
    if (!std.mem.eql(u8, head, "std")) {
        // Go's `bufio::Reader` where no module is `bufio`, or `fs::BufferedWriter` where
        // `std::fs` has no such type.
        const written = name.text[0 .. std.mem.indexOfScalar(u8, name.text, '<') orelse name.text.len];
        const j = std.mem.lastIndexOf(u8, written, "::").?;
        const module = file.lookup(head);
        const imported = if (module) |m| file.imported(m) else false;
        const repair = if (!imported) file.dottedRepair(name.start) else null;
        const dotted_import = if (repair) |r| (if (r.repair == .add_import) r.module else null) else null;
        // Let the dotted edit's replay diagnose a bad import. Don't recover a full
        // path through a different module that happens to have the same last name.
        if (dotted_import) |path| {
            if (module == null or !std.mem.eql(u8, path, file.modules.path(module.?))) return .err;
        }
        const m = module orelse {
            if (diagnostics == .speculative) return .err;
            if (std.mem.eql(u8, written, "pseudorandom::Generator")) {
                try report(diags, src, name.start, "unknown-type", "there is no type `pseudorandom::Generator`", @import("habits/io.zig").generator_fix);
                return .err;
            }
            if (!src.in_std and std.mem.eql(u8, written, "crc32fast::Hasher")) {
                try @import("habits/checksum.zig").hasherTypeHabit(diags, file, name);
                return .err;
            }
            if (type_habits.findType(.missing_module, name.text)) |fix| {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no type `{s}`: there is no module `{s}`", .{ name.text, head }), try fix.words(diags.arena, file.imported(Modules.root)));
                return .err;
            }
            if (try streamHabit(diags, src, name.start, written, written[0..j], written[j + 2 ..], true)) return .err;
            // Rust's `rustls::ClientConfig` and `native_tls::TlsStream`, OpenSSL's `ssl::SslStream`.
            if (isOneOf(head, &.{ "rustls", "native_tls", "openssl", "ssl", "tokio_rustls", "tokio_native_tls" })) if (TlsHabit.ofType(written[j + 2 ..])) |kind| {
                try report(diags, src, name.start, "unknown-type", try kind.message(diags.arena, name.text), kind.fix());
                return .err;
            };
            try report(diags, src, name.start, "unknown-type", try diags.print("there is no type `{s}`: there is no module `{s}`", .{ name.text, head }), try file.modules.near(diags.arena, head));
            return .err;
        };
        const index = typeIndex(types, file, name.text);
        if (index == null and diagnostics == .speculative) return .err;
        // A dotted site must pass its own trial. In particular, an import added by
        // another site's trial can load this type for the first time; a private type
        // here should not disqualify that other edit or be matched as a preexisting error.
        if (index == null or !seesType(src, infoAt(infos, index.?).*)) {
            const dotted = if (imported) file.dottedRepair(name.start) else repair;
            if (dotted != null) return .err;
        }
        const exists = index != null;
        // The retired `random::Generator` and other missing types in `std::random`.
        if (isRandomModule(file.modules.path(m)) and !exists) {
            try randomName(diags, src, file, name.start, "unknown-type", m, written[k + 2 ..]);
            return .err;
        }
        if (!src.in_std and file.modules.stdOnly(m)) {
            const only = stdOnlyOf(file.modules.path(m)).?;
            if (report_missing) try report(diags, src, name.start, "not-built", try diags.print("`{s}` is a type of `{s}`, which only `std` imports so far: it holds {s}", .{ name.text, only.path, only.holds }), only.instead);
            return .err;
        }
        if (!imported and report_missing and dotted_import == null) try file.missingImport(diags, src, name.start, try diags.print("`{s}` is not imported in this file", .{head}), m);
        if (exists) return null;
        // A type whose declaration failed to parse: that error is the use's.
        if (file.modules.erredIn(m, name.text[k + 2 ..])) return .err;
        if (std.mem.eql(u8, file.modules.path(m), "std::fs") and try streamHabit(diags, src, name.start, written, written[0..j], written[j + 2 ..], true)) return .err;
        const last = name.text[k + 2 ..];
        if (@import("habits/flags.zig").typeReplacement(file.modules.path(m), last)) |to| {
            try reportName(diags, src, name, "unknown-type", try diags.print("`std::flags` has no type `{s}`", .{last}), try diags.print("{s}::{s}", .{ head, to }));
            return .err;
        }
        // Zig's `AtomicFile`: a file replaced whole is an `fs::Draft`.
        if (std.mem.eql(u8, file.modules.path(m), "std::fs") and isDraftHabit(last)) {
            try reportName(diags, src, name, "unknown-type", try diags.print("there is no `{s}`: {s}", .{ name.text, draft_what }), try diags.print("{s}::Draft", .{name.text[0..k]}));
            return .err;
        }
        if (std.mem.eql(u8, file.modules.path(m), "std::fs") and std.mem.eql(u8, last, "OpenOptions")) {
            const io = @import("habits/io.zig");
            try report(diags, src, name.start, "unknown-type", io.open_options_why, try io.openOptionsFix(file, diags.arena));
            return .err;
        }
        // One `fs::File` for both directions, and an `fs::Error` beside `std::IoError`
        // (design/effects.md, Effects).
        if (std.mem.eql(u8, file.modules.path(m), "std::fs") and std.mem.eql(u8, last, "File")) {
            try report(diags, src, name.start, "unknown-type", "there is no `fs::File`: the file's type says how it is read or written", "write `fs::FileReader` to read, `fs::FileWriter` to write, or `fs::RandomAccessFile` to do both at offsets");
            return .err;
        }
        if (std.mem.eql(u8, file.modules.path(m), "std::fs") and std.mem.eql(u8, last, "Error")) {
            try report(diags, src, name.start, "unknown-type", "there is no `fs::Error`: every function on a file fails with `std::IoError`, as all I/O does", "write `std::IoError`");
            return .err;
        }
        // `std::crypto`'s names before, as `crypto::Hash`.
        if (std.mem.eql(u8, file.modules.path(m), "std::crypto")) if (renamedCryptoType(last)) |r| {
            try reportName(diags, src, name, "unknown-type", try diags.print("there is no `{s}`: {s}", .{ name.text, r.why }), try diags.print("{s}::{s}", .{ head, r.name }));
            return .err;
        };
        // Repairs `x509::PublicKey` and `x509::SignatureAlgorithm` imports to use `std::crypto`.
        if (std.mem.eql(u8, file.modules.path(m), "std::x509")) if (movedX509Type(last)) |r| {
            const message = try diags.print("there is no `{s}`: {s}", .{ name.text, r.why });
            const crypto = try file.fixModule(diags.arena, file.modules.find("std::crypto").?);
            if (crypto.imported)
                try reportName(diags, src, name, "unknown-type", message, try diags.print("{s}::{s}", .{ crypto.name, r.name }))
            else
                try report(diags, src, name.start, "unknown-type", message, try diags.print("write `{s}::{s}`{s}", .{ crypto.name, r.name, try crypto.hint(diags.arena) }));
            return .err;
        };
        // Go's `net.Error`, a second error type, and Rust's `TcpListener` and `TcpStream`.
        if (std.mem.eql(u8, file.modules.path(m), "std::net")) {
            if (std.mem.endsWith(u8, last, "Error")) {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: every function of the network fails with `std::IoError`, as files do, so a function that reads a file and answers a client names one error type", .{name.text}), "write `std::IoError`");
                return .err;
            }
            if (NetHabit.ofType(last)) |kind| {
                if (kind == .listen)
                    try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a socket that listens is a `net::Listener`", .{name.text}), "write `net::Listener`, opened with `net::Listener.open(address, io)`")
                else
                    try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a TCP connection is a `net::Connection`, a `std::Reader` and a `std::Writer`", .{name.text}), "write `net::Connection`, opened with `net::Connection.open(address, io)`, or accepted with `listener->accept(io)`");
                return .err;
            }
        }
        // Go's `tls.Config` and `tls.Conn`, Rust's `TlsStream`: `std::tls` has a connection and
        // its roots.
        if (std.mem.eql(u8, file.modules.path(m), "std::tls")) if (TlsHabit.ofType(last)) |kind| {
            try report(diags, src, name.start, "unknown-type", try kind.message(diags.arena, name.text), kind.fix());
            return .err;
        };
        // Go's `http.ResponseWriter` and `http.Handler`: a handler is a declared function that
        // returns its answer; Go's `http.ServeMux` and `http.Server`: a table of routes.
        if (std.mem.eql(u8, file.modules.path(m), "std::http")) {
            const handler = "declare the handler `fn name(req: http::Request, app: App, io: std::Io) http::Response!std::IoError`, and return its answer, as `return http::Response.text(200, text)`";
            if (isOneOf(last, &.{ "ResponseWriter", "Writer", "ResponseWriterImpl" })) {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a handler returns its answer, an `http::Response`, which `std` sends, so every exit shows its outcome", .{name.text}), handler);
                return .err;
            }
            if (isOneOf(last, &.{ "Handler", "HandlerFunc", "Handle" })) {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a handler is a declared function of the type `fn(own http::Request, A, std::Io) http::Response!std::IoError`, added to an `http::Routes<A>`", .{name.text}), handler);
                return .err;
            }
            if (isOneOf(last, &.{ "Error", "HttpError", "ClientError", "RequestError" })) {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: every failure of `std::http`, the client's and a body's read included, is a `std::IoError`, so a status is data, never an error", .{name.text}), "write `std::IoError`, whose kinds for the client are `BadUrl`, `BadHeader`, `BadBody`, `BadResponse`, `TooLarge` and `RedirectFailed`, and over `https://` TLS's, as `TlsFailed` and `CertificateUntrusted`; test `response.status` for a status");
                return .err;
            }
            if (isOneOf(last, &.{ "ServeMux", "Mux", "Router", "Server", "App" })) {
                try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a server is a table of routes, an `http::Routes<A>`, which `http::serve` runs", .{name.text}), "write `http::Routes<App>`, made with `http::Routes<App>.new()`, where `App` is the type of the value every handler is given");
                return .err;
            }
        }
        // Go's `time.Duration` and Rust's `std::time::Instant`: the types are `std`'s.
        if (std.mem.eql(u8, file.modules.path(m), "std::time") and isOneOf(last, &.{ "Duration", "Instant", "Timestamp" })) {
            try reportName(diags, src, name, "unknown-type", try diags.print("there is no `{s}`: spans and points of time are types of `std`, which `std::time`'s functions take and give", .{name.text}), try diags.print("std::{s}", .{last}));
            return .err;
        }
        // Go's `time.Time`, whose zero value, `time.Time{}`, stood for none.
        if (std.mem.eql(u8, file.modules.path(m), "std::time") and isOneOf(last, &.{ "Time", "SystemTime" })) {
            try report(diags, src, name.start, "unknown-type", try diags.print("there is no `{s}`: a moment on the calendar is a `std::Timestamp`, which `time::now(io)` gives", .{name.text}), "write `std::Timestamp`, or `?std::Timestamp` for a time that may be missing, null for none, where Go's zero `time.Time{}` stood for it");
            return .err;
        }
        if (isTestIoHabit(file.modules.path(m), last)) {
            try report(diags, src, name.start, "unknown-type", try diags.print("`std::testing` has no type `{s}`", .{last}), test_io_fix);
            return .err;
        }
        var near: Nearest = .{ .name = last };
        try nearModuleTypes(diags.arena, &near, types, infos, file, m);
        try report(diags, src, name.start, "unknown-type", try diags.print("`{s}` has no type `{s}`", .{ file.modules.path(m), last }), try near.fix(diags.arena));
        return .err;
    }
    if (!file.imported(Modules.root) and report_missing) try file.missingImport(diags, src, name.start, missing_std_message, Modules.root);
    if (!src.in_std and std.mem.eql(u8, name.text, "std::NarrowedIo")) {
        try reportName(diags, src, name, "unknown-type", "a narrowed capability has the same type as its source", "std::Io");
        return .err;
    }
    if (types.get(name.text) != null) return null;
    if (diagnostics == .speculative) return .err;
    if (type_habits.findType(.std_root, name.text)) |fix| {
        try reportTypeHabit(diags, src, name, fix, true);
        return .err;
    }
    try report(diags, src, name.start, "unknown-type", try diags.print("there is no type `{s}`", .{name.text}), try type_habits.nearStdTypeFix(diags.arena, name.text, infos));
    return .err;
}

/// Reports an error at `name`, a type's name as written, whose fix writes `text` in its
/// place, the type arguments after it kept.
fn reportName(diags: *diag.List, src: *const diag.Source, name: ast.Name, code: []const u8, message: []const u8, text: []const u8) !void {
    try reportSpan(diags, src, name.start, .{ name.start, @intCast(name.start + name.text.len) }, code, message, text);
}

/// Reports an error at `at` whose fix writes `text` in place of `span`.
fn reportSpan(diags: *diag.List, src: *const diag.Source, at: u32, span: [2]u32, code: []const u8, message: []const u8, text: []const u8) !void {
    try diags.addEdit(src, at, code, message, try diags.print("write `{s}`", .{text}), try diags.arena.dupe(diag.Piece, &.{.{ .start = span[0], .end = span[1], .text = text }}));
}

/// The end of the type named `name` as written, its type arguments in `<>` included.
fn writtenEnd(src: *const diag.Source, name: ast.Name) u32 {
    var k: u32 = @intCast(name.start + name.text.len);
    if (k >= src.text.len or src.text[k] != '<') return k;
    var depth: usize = 0;
    while (k < src.text.len) : (k += 1) switch (src.text[k]) {
        '<' => depth += 1,
        '>' => {
            depth -= 1;
            if (depth == 0) return k + 1;
        },
        else => {},
    };
    return k;
}

/// Reports `std::List`, the built-in container `bare` named through `std`, at `offset`.
pub fn builtinPath(diags: *diag.List, src: *const diag.Source, offset: u32, bare: []const u8) !void {
    try report(diags, src, offset, "builtin-path", try diags.print("`{s}` is a built-in container, written bare in every file: there is no `std::{s}`", .{ bare, bare }), try diags.print("write `{s}`", .{bare}));
}

/// The type arguments written after a name, as `u32, String` in `Pair<u32, String>`,
/// each resolved and as written.
pub const TypeArgs = struct { types: []const Type, texts: []const []const u8 };

/// The value of a constant an array's length names, null after an error, and its type.
pub const Length = struct { value: ?i128, type: Type, declaration: ?u32 = null };

pub const NamedDecl = struct { index: u32, alias: bool };

/// The type parameter of `scope` that `name` names, if one does. Type arguments after it
/// are reported.
pub fn scoped(diags: *diag.List, src: *const diag.Source, scope: []const Scoped, name: ast.Name, args: ?TypeArgs) !?Type {
    for (scope) |p| {
        if (!std.mem.eql(u8, p.name, name.text)) continue;
        if (args != null) {
            try reportSpan(diags, src, name.start, .{ name.start, writtenEnd(src, name) }, "type-arguments", try diags.print("`{s}` is a type parameter, so it takes no type arguments", .{name.text}), name.text);
            return .err;
        }
        return p.type;
    }
    return null;
}

/// The struct or enum `i`, named `name`, with the type arguments `args` after it, if it
/// has any: an instance, when it is generic. Reports a count of type arguments that is not
/// the count of its type parameters. `hint` is the type the name likely stands for, where
/// one is known: given for it, an instance of `i` gives the fix its type arguments.
pub fn withArgs(diags: *diag.List, src: *const diag.Source, ts: *Types, name: ast.Name, i: u32, args: ?TypeArgs, hint: ?Type) !Type {
    const d = ts.typeAt(i).*;
    const d_name = spelledIn(src, d.src, d.name);
    const given = if (args) |a| a.types.len else 0;
    const params = if (d.generic != null) d.args else &.{};
    if (given == params.len and given > 0) for (params, args.?.types, args.?.texts, 0..) |p, a, written, at| {
        // A constraint written in a type argument has had its error.
        if (a == .err or std.mem.indexOf(u8, written, ": ") != null) continue;
        // `std::List` has had its error (`builtin-path`): the type is named as its fix writes it.
        const text = try bareBuiltins(diags.arena, written);
        const info = ts.typeAt(p.namedIndex().?).*;
        for (info.constraints) |k| if (!ts.satisfies(a, k)) {
            try report(diags, src, name.start, "unmet-constraint", try diags.print("`{s}` takes {f} that implements `{s}`, and `{s}` doesn't", .{ d_name, diag.an(info.name), spelledIn(src, ts.typeAt(k).src, ts.typeAt(k).name), text }), try unmetFixIn(diags, ts, a, k, src));
            return .err;
        };
        if (info.numeric.count() > 0 and !numeric.meetsAll(ts.typeSlice(), info.numeric, a)) {
            const u = try numeric.unmet(diags, ts.typeSlice(), info.numeric, d_name, info.name, a, text, try diags.print("`{s}` isn't", .{text}));
            try report(diags, src, name.start, "unmet-constraint", u.message, u.fix);
            return .err;
        }
        // `std::Hash` before `std::Equality`: the fix for a key type without either names both.
        for ([_]StdIface{ .hash, .eq, .ord, .any_thread, .clone }) |s| if (info.std_ifaces.contains(s)) {
            // Whether a struct writes its own `==` and `hash` is known once every one is
            // read, and what a type holds, for `std::AnyThread`, once every field is.
            if ((s == .eq or s == .hash or s == .any_thread or s == .clone) and !ts.fns_ready) {
                try ts.std_checks.append(ts.arena, .{ .src = src, .at = name.start, .decl = d_name, .param = info.name, .text = text, .arg = a, .iface = s });
                continue;
            }
            if (try stdUnmetFix(diags, ts, a, s, src)) |u| {
                try report(diags, src, name.start, "unmet-constraint", try diags.print("`{s}` takes {f} that {s}, and `{s}` doesn't{s}", .{ d_name, diag.an(info.name), s.meeting(), text, u.why }), u.fix);
                return .err;
            }
        };
        if (info.is_error and !(a.namedIndex() != null and ts.typeAt(a.namedIndex().?).is_error)) {
            try report(diags, src, name.start, "unmet-constraint", try diags.print("`{s}` takes {f} that implements `std::Error`, and `{s}` doesn't", .{ d_name, diag.an(info.name), text }), "give an error type, an enum or a struct that declares `implements std::Error`");
            return .err;
        }
        if (cTypedefArgument(ts.typeSlice(), i, a, text)) {
            const here = try typeNameIn(diags.arena, ts.typeSlice(), a, src);
            var as_here: std.ArrayList(u8) = .empty;
            var held: std.ArrayList(u8) = .empty;
            for (args.?.texts, 0..) |x, j| {
                const sep = if (j > 0) ", " else "";
                try as_here.print(diags.arena, "{s}{s}", .{ sep, if (j == at) here else x });
                try held.print(diags.arena, "{s}{s}", .{ sep, if (j == at) "Held" else x });
            }
            try report(diags, src, name.start, "c-argument", try diags.print("`{s}` names a type of `c.h`, given for `{s}` of `{s}`, a generic type of this package: it is `{s}` here, so this is `{s}<{s}>`, as if no C type were named, and on another target it may be a pointer, which is no type argument", .{ text, info.name, d_name, here, d_name, as_here.items }), try diags.print("hold it in a struct of this package's, as `struct Held {{ value: {s} }}`, and give `{s}<{s}>`: a struct that holds a type of `c.h` has one owner on every target", .{ text, d_name, held.items }));
            return .err;
        }
        // Whether an `export struct` holds a raw pointer is known once every field is read.
        const pa: Types.PointerArg = .{ .src = src, .at = name.start, .decl = i, .param = p, .arg = a };
        if (!ts.fns_ready) {
            try ts.pointer_args.append(ts.arena, pa);
        } else if (!try ts.pointerArg(pa)) return .err;
    };
    if (given == params.len) return if (given == 0) Type.ofNamed(i) else ts.instance(i, args.?.types);
    if (params.len == 0) {
        try reportSpan(diags, src, name.start, .{ name.start, writtenEnd(src, name) }, "type-arguments", try diags.print("`{s}` is not generic, so it takes no type arguments", .{d_name}), name.text);
        return .err;
    }
    var names: std.ArrayList(u8) = .empty;
    for (params, 0..) |p, k| try names.print(diags.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == params.len) " and " else ", ", ts.typeAt(p.namedIndex().?).name });
    // The arguments given, with `…` for each that is missing, and without those too many.
    var fixed: std.ArrayList(u8) = .empty;
    for (0..params.len) |k| try fixed.print(diags.arena, "{s}{s}", .{ if (k > 0) ", " else "", if (k < given) args.?.texts[k] else if (given == 0) "u32" else "…" });
    const count = try diags.print("{d} type argument{s}, for {s}", .{ params.len, if (params.len == 1) "" else "s", names.items });
    if (given == 0) {
        const message = try diags.print("`{s}` is generic, so its name is followed by its {s}", .{ d_name, count });
        // The type the value here has, as `Tree<T>` for a pattern of a `match` on one.
        if (hint) |h| if (h.namedIndex()) |k| if (k != i and ts.typeAt(k).generic == i) {
            try report(diags, src, name.start, "type-arguments", message, try diags.print("write `{s}`, the type the value has here", .{try typeNameIn(diags.arena, ts.typeSlice(), Type.ofNamed(k), src)}));
            return .err;
        };
        try report(diags, src, name.start, "type-arguments", message, try diags.print("write them after it, as in `{s}<{s}>`", .{ d_name, fixed.items }));
    } else {
        try report(diags, src, name.start, "type-arguments", try diags.print("`{s}` takes {s}, and is given {d}", .{ d_name, count, given }), try diags.print("write `{s}<{s}>`", .{ d_name, fixed.items }));
    }
    return .err;
}

/// Where a written type stands, which decides whether it can be a `T!E`: only a return
/// type and a local's can.
pub const TypeAt = enum { ret, local, param, field };

/// Whether C reads a value of type `t` (see `valueMeant`).
pub fn cReads(types: Infos, t: Type) bool {
    if (t == .void or t == .bool or t.isNumber()) return true;
    const i = t.base().namedIndex() orelse return false;
    const info = infoAt(types, i).*;
    if (t.depth() > 0) return t.depth() == 1 and info.pointer;
    return info.param or info.pointer or info.exported or info.c_record != null;
}

pub const ResolveOptions = struct {
    hole: ?u64 = null,
    remember_spelling: bool = true,
    name_diagnostics: NameDiagnostics = .all,
};

/// Resolves `written`, a type as the parser spells it (see `parseType`), standing at `at`.
/// `names` resolves each name in it, with `fn named(names, ast.Name, ?TypeArgs, *?NamedDecl) !Type`.
/// It returns the declaration alongside the resolved type, which does not retain aliases.
/// Reports a `T!E` whose sides break the rules, a `T!E` where none can be, and a `void`
/// anywhere: there is none. `hole` is the length of the literal the type is
/// given for, which `_` stands for as the length of the outer array, as in `[_]u32`.
pub fn resolveWritten(diags: *diag.List, src: *const diag.Source, ts: *Types, written: ast.Name, at: TypeAt, names: anytype, options: ResolveOptions) !Type {
    var w: Written(@TypeOf(names)) = .{ .diags = diags, .src = src, .types = ts, .whole = written, .names = names, .at = at, .hole = options.hole, .given = options.hole != null };
    const t = try w.resolve(written.text);
    if (options.remember_spelling and t != .err and w.alias != null) {
        const plain = w.references.items.len == 0;
        try ts.type_spellings.put(ts.arena, .{ .src = src, .start = written.start }, .{
            .text = written.text,
            .declaration = if (plain) w.alias else null,
            .references = try ts.arena.dupe(AliasSpelling.Reference, w.references.items),
            // These spellings cannot be replayed in a different type parameter or C scope.
            .repeatable = plain or (!ts.isOpen(t) and !w.names_c),
        });
    }
    if (t == .err) return .err;
    const types = ts.typeSlice();
    const b = t.base();
    // A slice is a view, which a field never holds; `std`'s own `Slice` holds what one is.
    if (at == .field and !src.in_std) if (ts.sliceIn(t)) |of| {
        const name: TypeText = .{ .resolved = try typeNameIn(diags.arena, types, t, src), .written = if (w.alias != null) written.text else null };
        const item = try typeNameIn(diags.arena, types, of, src);
        try report(diags, src, written.start, "view-field", try diags.print("a field can't hold a slice, {f}: a slice is a view of items another value holds, and a field holds what it owns", .{name}), try diags.print("hold the items, `List<{s}>`, and give the field `.clone()` of the slice", .{item}));
        return .err;
    };
    // A capability: only a parameter or a local holds one, whole.
    if (!src.in_std) if (ts.capabilityIn(t)) |cap| if (!((at == .param or at == .local) and ts.capability(t) != null)) {
        try capabilityPlace(diags, src, ts, written.start, t, cap, at);
        return .err;
    };
    // Field results are reported after the field graph is available (see `ResultField`).
    if (!b.isUnion() or at != .param) return t;
    const name = try typeNameIn(diags.arena, types, t, src);
    const value = try typeNameIn(diags.arena, types, b.unionValue(), src);
    try report(diags, src, written.start, "result-place", try diags.print("a parameter can't be {f}: a value or an error is only the return type of a function or the type of a local", .{diag.an(name)}), if (b.unionValue() == .void) "test the result before the call, and pass nothing" else try diags.print("take {f}, and test the result before the call, as in `if r.error != null {{ … }}`", .{diag.an(value)}));
    return .err;
}

/// Owning alternative to a slice result. Clone the slice itself, not its wrapper.
pub fn sliceReturnOwner(diags: *diag.List, src: *const diag.Source, ts: *const Types, ret: Type, item: Type) ![]const u8 {
    const name = try typeNameIn(diags.arena, ts.typeSlice(), item, src);
    if (ts.isSlice(ret)) return diags.print("return an owner, `List<{s}>`, and `.clone()` of the slice", .{name});
    if (ret.isOptional() and ts.isSlice(ret.item())) return diags.print("if the items can be cloned, return `?List<{s}>`: clone the present slice and return `null` unchanged", .{name});
    return diags.print("if the items can be cloned, return `List<{s}>` in place of the slice: clone the slice itself and keep any absence or error unchanged", .{name});
}

fn capabilityPlace(diags: *diag.List, src: *const diag.Source, ts: *const Types, start: u32, t: Type, cap: Capability, at: TypeAt) !void {
    const name = try typeNameIn(diags.arena, ts.typeSlice(), t, src);
    const fix = try cap.passFix(diags);
    const source = cap.source();
    switch (at) {
        .field => try report(diags, src, start, "capability-place", try diags.print("a field can't hold `{s}`: `{s}` is a capability, which only a parameter or a local holds, so a call shows what it can reach", .{ name, cap.typeName() }), fix),
        .ret => try report(diags, src, start, "capability-place", try diags.print("a function can't return `{s}`: `{s}` is a capability, which only a parameter or a local holds, and {s}", .{ name, cap.typeName(), source }), fix),
        .param, .local => try report(diags, src, start, "capability-place", try diags.print("`{s}` holds `{s}`, a capability, which only a parameter or a local holds, whole", .{ name, cap.typeName() }), try diags.print("take `{s}` itself", .{cap.param()})),
    }
}

/// Reads a type in its one spelling (see `resolveWritten`).
fn Written(comptime Names: type) type {
    return struct {
        diags: *diag.List,
        src: *const diag.Source,
        types: *Types,
        whole: ast.Name,
        names: Names,
        at: TypeAt,
        /// What `_` stands for as the length of the outer array, taken by the first array
        /// read (see `resolveWritten`).
        hole: ?u64,
        /// Whether a literal's length was given, for `_` elsewhere than the outer array.
        given: bool,
        /// Whether the type being read stands right after a `*`, where a C struct may.
        pointee: bool = false,
        alias: ?u32 = null,
        names_c: bool = false,
        references: std.ArrayList(AliasSpelling.Reference) = .empty,

        const W = @This();

        fn named(w: *W, name: ast.Name, args: ?TypeArgs) !Type {
            w.names_c = w.names_c or std.mem.startsWith(u8, name.text, "c::");
            var found: ?NamedDecl = null;
            const t = try w.names.named(name, args, &found);
            if (found) |d| {
                if (d.alias) w.alias = d.index;
                // A bare name needs no list. A name inside a compound spelling
                // (including the head of a generic application) does.
                if (name.text.len != w.whole.text.len)
                    try w.references.append(w.diags.arena, .{ .text = name.text, .index = d.index, .kind = .type });
            }
            return t;
        }

        pub fn resolve(w: *W, text: []const u8) error{OutOfMemory}!Type {
            const d = std.mem.indexOfNone(u8, text, "?") orelse text.len;
            const rest = text[d..];
            const behind = w.pointee;
            w.pointee = false;
            var t: Type = undefined;
            // A function type's return type holds any `!` after it, also in a slice or an
            // array of function values. Any other `!` outside parentheses splits the whole
            // type, as `?` and `[]` bind tighter: `?u8!E` and `[]u8!E` are a value or an error.
            const of_fn = std.mem.startsWith(u8, rest, "fn(") or std.mem.startsWith(u8, rest, "export fn(") or (rest.len > 0 and rest[0] == '[' and bracketsOfFn(rest));
            if (!of_fn) if (topBang(text)) |k| return w.result(text, unparen(text[0..k]), unparen(text[k + 1 ..]));
            if (std.mem.startsWith(u8, rest, "fn(")) {
                t = try w.func(rest);
            } else if (std.mem.startsWith(u8, rest, "export fn(")) {
                t = try w.exportFn(rest);
            } else if (std.mem.startsWith(u8, rest, "[]")) {
                t = try w.slice(rest[2..]);
            } else if (std.mem.startsWith(u8, rest, "...")) {
                t = try w.variadic(rest);
            } else if (rest[0] == '[') {
                t = try w.array(rest);
            } else if (rest[0] == '(') {
                t = try w.resolve(rest[1 .. rest.len - 1]);
                // `?(u8!E)`: no type holds a `T!E`, so an optional's item is none.
                if (d > 0 and t != .err and t.isUnion()) return w.optionalResult(text, text[0..d], t);
            } else if (std.mem.eql(u8, rest, "Ptr<void>")) {
                // C's `void*` with C's `void` as what it points to: `AnyPtr`.
                const at = w.partStart(rest);
                const message = "there is no `void`: a pointer to what the program can't name, C's `void*`, is `AnyPtr`";
                if (std.mem.startsWith(u8, w.src.text[at..], rest))
                    try w.diags.addEdit(w.src, at, "void-type", message, "write `AnyPtr`", try w.diags.arena.dupe(diag.Piece, &.{.{ .start = at, .end = at + @as(u32, @intCast(rest.len)), .text = "AnyPtr" }}))
                else
                    try report(w.diags, w.src, at, "void-type", message, "write `AnyPtr`");
                return .err;
            } else if (std.mem.startsWith(u8, rest, "Ptr<") and rest[rest.len - 1] == '>') {
                // The parser reads `Ptr<T>` with one type argument as a pointer (`TypeNode`).
                if (argCount(rest["Ptr<".len .. rest.len - 1]) != 1) {
                    try report(w.diags, w.src, w.partStart(rest), "type-arguments", try w.diags.print("`Ptr` takes one type argument, the type it points to, and `{s}` gives another count", .{rest}), "write `Ptr<T>` with the one type the pointer points to, as `Ptr<u8>`; a pointer to what the program can't name, C's `void*`, is `AnyPtr`");
                    return .err;
                }
                w.pointee = true;
                const to = try w.resolve(rest["Ptr<".len .. rest.len - 1]);
                t = if (to == .err) .err else if (try w.valueMeant(text[0..d], rest, to)) .err else try w.types.pointer(to);
            } else if (std.mem.eql(u8, rest, "AnyPtr")) {
                t = try w.types.pointer(.void);
            } else if (std.mem.eql(u8, rest, "Ptr") or std.mem.startsWith(u8, rest, "AnyPtr<")) {
                const message = if (rest.len == "Ptr".len) "`Ptr` takes one type argument, the type it points to" else try w.diags.print("`AnyPtr` points to what the program can't name, so it takes no type argument, and `{s}` gives one", .{rest});
                try report(w.diags, w.src, w.partStart(rest), "type-arguments", message, "write `Ptr<T>` with the type the pointer points to, as `Ptr<u8>`, or `AnyPtr` for C's `void*`");
                return .err;
            } else if (std.mem.eql(u8, rest, "void")) {
                // C's, Zig's and Rust's `void` for nothing, here and as `Pair<void, u8>`.
                try report(w.diags, w.src, w.partStart(rest), "void-type", "there is no `void`: a function that returns nothing has no return type, one that may fail writes the error type alone, as `!ParseError`, and C's `void*` is `AnyPtr`", "write the type of a value, or leave the type out where none is needed");
                return .err;
            } else if (std.mem.indexOfScalar(u8, rest, '<')) |lt| {
                t = try w.generic(rest[0..lt], rest[lt + 1 .. rest.len - 1]);
            } else {
                if (!w.src.in_std and std.mem.eql(u8, rest, "std::Scheduler")) {
                    const at = w.partStart(rest);
                    try w.diags.addEdit(w.src, at, "old-scheduler", "`std::Scheduler` was replaced by concrete `std::Cpu`", "write `std::Cpu`; callers holding `io` derive `let cpu = io.cpu()` first", try w.diags.arena.dupe(diag.Piece, &.{.{ .start = at, .end = at + @as(u32, @intCast(rest.len)), .text = "std::Cpu" }}));
                    return .err;
                }
                t = try w.named(.{ .text = rest, .start = w.partStart(rest) }, null);
                if (t != .err and std.mem.startsWith(u8, rest, "c::")) t = try w.cNamed(text, rest, t, behind and d == 0);
            }
            if (!w.src.in_std and w.types.capability(t) == .capability) {
                try report(w.diags, w.src, w.partStart(rest), "sealed-capability", "`std::Capability` is sealed: only `std` names it in a signature", "take `cpu: std::Cpu` for compute or channel waits, or `io: std::Io` for I/O");
                return .err;
            }
            if (t != .err and t.depth() + d > Type.max_depth) {
                try report(w.diags, w.src, w.partStart(text), "optional-depth", try w.diags.print("this type has {d} `?`, and a type has at most {d}", .{ t.depth() + d, Type.max_depth }), try w.diags.print("write at most {d}; to tell apart more kinds of nothing than a few `?` do, hold an enum with a variant for each", .{Type.max_depth}));
                return .err;
            }
            if (t != .err and !t.isUnion()) if (t.namedIndex()) |i| {
                const seen = w.types.typeAt(i).seen;
                if (i >= w.types.frozen.len and (seen == null or !seen.?.written)) (try w.types.edit(i)).seen = .{ .src = w.src, .at = w.innerStart(rest) orelse w.partStart(rest), .written = true };
            };
            for (0..d) |_| t = t.optional();
            return t;
        }

        /// `[]item`, a slice, written `[]` and `text`. What it views can't be a `T!E` or an
        /// interface value, nor a slice, which no list holds.
        pub fn slice(w: *W, text: []const u8) !Type {
            const t = try w.resolve(unparen(text));
            if (t == .err) return .err;
            return w.sliceOf(t, w.partStart(text) -| 2);
        }

        /// `...item`, written `text`: a variadic parameter's habit, read as the slice
        /// `[]item` it stands for, or, where `item` is a name that names no type and is near
        /// none, as `Args`, a parameter pack. Neither exists: a function takes many
        /// values of one type as one slice. A name near a type's, as `Strng`, is a variadic's
        /// with a typo: its `unknown-type` stays, and names the type.
        pub fn variadic(w: *W, text: []const u8) !Type {
            const item = text[3..];
            const at = w.partStart(text);
            const before = w.diags.items.items.len;
            const t = try w.resolve(unparen(item));
            const added = w.diags.items.items[before..];
            const unknown = for (added) |d| {
                if (!std.mem.eql(u8, d.name, "unknown-type") or std.mem.startsWith(u8, d.fix orelse "", Nearest.lead)) break false;
            } else added.len > 0;
            if (t == .err and unknown and std.mem.indexOfNone(u8, item, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_") == null) {
                w.diags.items.shrinkRetainingCapacity(before);
                try report(w.diags, w.src, at, "pack", try w.diags.print("there are no packs, as `{s}`: a callback gets no arguments passed beside it, so a call always shows the call that runs", .{text}), ast.pack_take_fix);
                return .err;
            }
            const message = try w.diags.print("there are no variadic parameters, as `{s}`: a function takes many values of one type as one slice, `[]{s}`, which a call passes as one value", .{ text, item });
            const code = try w.diags.print("[]{s}", .{item});
            if (std.mem.startsWith(u8, w.src.text[at..], text)) {
                try reportSpan(w.diags, w.src, at, .{ at, @intCast(at + text.len) }, "variadic", message, code);
            } else {
                try report(w.diags, w.src, at, "variadic", message, try w.diags.print("write `{s}`", .{code}));
            }
            if (t == .err) return .err;
            return w.sliceOf(t, at);
        }

        /// The slice of `t`, written at `at`.
        fn sliceOf(w: *W, t: Type, at: u32) !Type {
            const shown = try typeNameIn(w.diags.arena, w.types.typeSlice(), t, w.src);
            if (t.base().isUnion()) {
                try report(w.diags, w.src, at, "result-place", try w.diags.print("a slice can't view items of `{s}`: a value or an error is only the return type of a function or the type of a local", .{shown}), "test each result as it comes, and keep the values, or the errors, in a `List`");
                return .err;
            }
            if (if (w.src.in_std) null else w.types.capabilityIn(t)) |cap| {
                try report(w.diags, w.src, at, "capability-place", try w.diags.print("a slice can't view items of `{s}`: `{s}` is a capability, which only a parameter or a local holds, whole", .{ shown, cap.typeName() }), try w.diags.print("take `{s}` itself", .{cap.param()}));
                return .err;
            }
            if (w.types.ifaceIn(t)) |i| {
                const iface = spelledIn(w.src, w.types.typeAt(i).src, w.types.typeAt(i).name);
                try report(w.diags, w.src, at, "interface-place", try w.diags.print("a slice can't view items of `{s}`: an interface value is a borrow of a value that implements `{s}`, which only a parameter holds", .{ shown, iface }), try w.diags.print("view items of the type that implements `{s}`, or of a type parameter, as `W` with `{s}` after the function's name", .{ iface, try anyOf(w.diags, iface) }));
                return .err;
            }
            if (w.types.sliceIn(t)) |of| {
                const item = try typeNameIn(w.diags.arena, w.types.typeSlice(), of, w.src);
                try report(w.diags, w.src, at, "view-place", try w.diags.print("a slice can't view items of `{s}`: a slice is a view, which no list holds, so there are no items of it to view", .{shown}), try w.diags.print("view the lists that hold the items, `[]List<{s}>`: a list of lists is borrowed as one, and each of its lists as a `[]{s}`", .{ item, item }));
                return .err;
            }
            return w.types.slice(t);
        }

        /// `[N]item`, an array, written `text`. `N` is an integer literal or the name of a
        /// constant of an integer type, at least 0. What it holds can't be a `T!E`, an
        /// interface value or a slice, as a slice's items can't.
        pub fn array(w: *W, text: []const u8) !Type {
            const hole = w.hole;
            w.hole = null;
            const close = std.mem.indexOfScalar(u8, text, ']').?;
            const len_text = text[1..close];
            const at = w.innerStart(text) orelse w.partStart(len_text) -| 1;
            const item_text = text[close + 1 ..];
            const t = try w.resolve(unparen(item_text));
            const n = (if (std.mem.eql(u8, len_text, "_")) try w.holeLength(text, item_text, at, hole) else try w.length(len_text, at)) orelse return .err;
            if (t == .err) return .err;
            const shown = try typeNameIn(w.diags.arena, w.types.typeSlice(), t, w.src);
            if (t.base().isUnion()) {
                try report(w.diags, w.src, at, "result-place", try w.diags.print("an array can't hold items of `{s}`: a value or an error is only the return type of a function or the type of a local", .{shown}), "test each result as it comes, and keep the values, or the errors, in the array");
                return .err;
            }
            if (if (w.src.in_std) null else w.types.capabilityIn(t)) |cap| {
                try report(w.diags, w.src, at, "capability-place", try w.diags.print("an array can't hold items of `{s}`: `{s}` is a capability, which only a parameter or a local holds, whole", .{ shown, cap.typeName() }), try w.diags.print("take `{s}` itself", .{cap.param()}));
                return .err;
            }
            if (w.types.ifaceIn(t)) |i| {
                const iface = spelledIn(w.src, w.types.typeAt(i).src, w.types.typeAt(i).name);
                try report(w.diags, w.src, at, "interface-place", try w.diags.print("an array can't hold items of `{s}`: an interface value is a borrow of a value that implements `{s}`, which only a parameter holds", .{ shown, iface }), try w.diags.print("hold items of the type that implements `{s}`, or of an enum with a variant for each such type", .{iface}));
                return .err;
            }
            // Provisional: an array holds owners, as a field does.
            if (w.types.sliceIn(t)) |of| {
                const item = try typeNameIn(w.diags.arena, w.types.typeSlice(), of, w.src);
                try report(w.diags, w.src, at, "view-place", try w.diags.print("an array can't hold slices, `{s}`: a slice is a view of items another value holds, and an array holds what it owns", .{shown}), try w.diags.print("hold the items' owners, `[{s}]List<{s}>`, and give each `.clone()` of its slice", .{ len_text, item }));
                return .err;
            }
            return w.types.array(n, t);
        }

        /// The length `_` stands for in `[_]item`, an array written `text` at `at`: `hole`,
        /// the length of the literal it types. Null after an error, where there is none.
        fn holeLength(w: *W, text: []const u8, item: []const u8, at: u32, hole: ?u64) !?u64 {
            if (hole) |n| return n;
            // Provisional: `_` is the outer length only.
            if (w.given) {
                try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("`_` stands only for the length of the outer array, the literal's own, and `{s}` is inside it", .{text}), "write the inner length, as in `[_][2]u8`");
                return null;
            }
            try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("`_` in `{s}` is the length of the array literal the type is given for, and there is none here", .{text}), try w.diags.print("write the length, as in `[4]{s}`; for a length known only as the program runs, hold the items in a `List<{s}>`", .{ item, item }));
            return null;
        }

        /// The length of an array, `text` as written at `at`: an integer literal, or a
        /// constant of an integer type. Null after an error.
        fn length(w: *W, text: []const u8, at: u32) !?u64 {
            if (std.ascii.isDigit(text[0])) {
                if (lexer.spanLiteral(text) != .none) {
                    try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("the length of an array is an integer, and `{s}` is a span of time, a `std::Duration`", .{text}), try w.diags.print("write the number of items, as `[4]`; or declare a count of the span in a unit, as `const COUNT: usize = usize({s} / 1ms)`, and write `[COUNT]`", .{text}));
                    return null;
                }
                switch (lexer.parseInt(text)) {
                    .value => |n| return n,
                    .too_large => {
                        try report(w.diags, w.src, at, "array-length", try w.diags.print("`{s}` is too long a length for an array", .{text}), "hold so many items in a `List`");
                        return null;
                    },
                    // Reported by the parser (`arrayLength`), as anywhere else.
                    .leading_zero, .malformed => return null,
                }
            }
            const found = try w.names.length(.{ .text = text, .start = at + 1 }) orelse {
                try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("the length of an array is an integer literal or a constant, and there is no constant `{s}`", .{text}), try lengthFix(w.diags.arena, text));
                return null;
            };
            if (found.type == .err) return null;
            if (found.declaration) |index| try w.references.append(w.diags.arena, .{ .text = text, .index = index, .kind = .constant });
            if (!found.type.isInt()) {
                const type_name = try typeNameIn(w.diags.arena, w.types.typeSlice(), found.type, w.src);
                // A span is a count only in a unit: the fix names one, and keeps the span.
                const fix = if (std.mem.eql(u8, type_name, "std::Duration"))
                    try w.diags.print("declare a count of it in a unit, as `const {s}_SECONDS: usize = usize({s} / 1s)`, and write `[{s}_SECONDS]`", .{ text, text, text })
                else
                    try w.diags.print("declare `{s}` with an integer type, as `const {s}: usize = …`", .{ text, text });
                try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("the length of an array is an integer, and `{s}` is {f}", .{ text, diag.an(type_name) }), fix);
                return null;
            }
            const v = found.value orelse return null;
            if (v < 0) {
                try report(w.diags, w.src, at + 1, "array-length", try w.diags.print("`{s}` is {d}, and an array's length is 0 or more", .{ text, v }), try w.diags.print("give `{s}` a value of 0 or more", .{text}));
                return null;
            }
            return @intCast(v);
        }

        /// `name<inner>`: a name with type arguments, which are separated by `, `.
        pub fn generic(w: *W, name: []const u8, inner: []const u8) !Type {
            var types: std.ArrayList(Type) = .empty;
            var texts: std.ArrayList([]const u8) = .empty;
            var ok = true;
            var depth: usize = 0;
            var from: usize = 0;
            for (inner, 0..) |ch, k| {
                switch (ch) {
                    '<', '(' => depth += 1,
                    '>', ')' => depth -= 1,
                    else => {},
                }
                const last = k + 1 == inner.len;
                if (!(last or (ch == ',' and depth == 0))) continue;
                const arg = inner[from..if (last) k + 1 else k];
                from = k + 2;
                const colon = std.mem.indexOf(u8, arg, ": ");
                if (colon) |k_| {
                    ok = false;
                    try report(w.diags, w.src, w.partStart(arg), "constraint-place", try w.diags.print("a constraint, as `{s}` here, is written where the type parameter is declared, or after the type of the value a function attached to a generic type is declared on, which adds one", .{arg}), try w.diags.print("write `{s}` here, and the constraint after `{s}` where it is declared, as in `<{s}>`", .{ arg[0..k_], arg[0..k_], arg }));
                }
                const t = try w.resolve(if (colon) |k_| arg[0..k_] else arg);
                try texts.append(w.diags.arena, arg);
                try types.append(w.diags.arena, t);
                if (t == .err) {
                    ok = false;
                } else if (!t.base().isUnion() and w.types.sliceIn(t) != null) {
                    ok = false;
                    try report(w.diags, w.src, w.partStart(arg), "view-place", try w.diags.print("a type argument can't be a slice, `{s}`: a slice is a view of items another value holds, and a value of `{s}` may hold what it is given", .{ arg, name }), try w.diags.print("give the items' owner, `List<{s}>`, and `.clone()` of each slice", .{try typeNameIn(w.diags.arena, w.types.typeSlice(), w.types.sliceItem(t.base()).?, w.src)}));
                } else if (if (w.src.in_std) null else w.types.capabilityIn(t)) |cap| {
                    ok = false;
                    try report(w.diags, w.src, w.partStart(arg), "capability-place", try w.diags.print("a type argument can't be `{s}`: `{s}` is a capability, which only a parameter or a local holds", .{ arg, cap.typeName() }), try cap.passFix(w.diags));
                } else if (w.types.ifaceIn(t)) |i| {
                    ok = false;
                    const iface = spelledIn(w.src, w.types.typeAt(i).src, w.types.typeAt(i).name);
                    try report(w.diags, w.src, w.partStart(arg), "interface-place", try w.diags.print("a type argument can't be {f}: an interface value is a borrow of a value that implements `{s}`, which only a parameter holds", .{ diag.an(arg), iface }), try w.diags.print("give the type that implements `{s}`, or a type parameter {s}, as `W` in `{s}`", .{ iface, if (std.mem.eql(u8, iface, StdIface.format.name())) "of any type" else "constrained by it", try anyOf(w.diags, iface) }));
                } else if (t.base().isUnion()) {
                    ok = false;
                    const b = t.base();
                    const err = try typeNameIn(w.diags.arena, w.types.typeSlice(), b.unionError(), w.src);
                    try report(w.diags, w.src, w.partStart(arg), "result-place", try w.diags.print("a type argument can't be {f}: a value or an error is only the return type of a function or the type of a local", .{diag.an(arg)}), if (b.unionValue() == .void) try w.diags.print("give the error, `?{s}`", .{err}) else try w.diags.print("give the value's type, `{s}`, or the error's, `?{s}`", .{ try typeNameIn(w.diags.arena, w.types.typeSlice(), b.unionValue(), w.src), err }));
                }
            }
            const t = try w.named(.{ .text = name, .start = w.partStart(name) }, .{ .types = types.items, .texts = texts.items });
            return if (ok) t else .err;
        }

        /// `fn(T, mut U) R`, a function type, written `text`. Each parameter's type follows
        /// the rules for a parameter's, and the return type those for a function's.
        pub fn func(w: *W, text: []const u8) !Type {
            const diags = w.diags;
            var depth: usize = 0;
            const close = for (text[2..], 2..) |ch, k| switch (ch) {
                '(', '<' => depth += 1,
                ')', '>' => {
                    depth -= 1;
                    if (depth == 0) break k;
                },
                else => {},
            } else unreachable;
            var modes: std.ArrayList(C.Mode) = .empty;
            var args: std.ArrayList(Type) = .empty;
            // Each parameter as written, its mode included.
            var written: std.ArrayList([]const u8) = .empty;
            var ok = true;
            const inner = text[3..close];
            var from: usize = 0;
            depth = 0;
            for (inner, 0..) |ch, k| {
                switch (ch) {
                    '<', '(' => depth += 1,
                    '>', ')' => depth -= 1,
                    else => {},
                }
                const last = k + 1 == inner.len;
                if (!(last or (ch == ',' and depth == 0))) continue;
                var arg = inner[from..if (last) k + 1 else k];
                try written.append(diags.arena, arg);
                from = k + 2;
                var mode: C.Mode = .borrow;
                if (std.mem.startsWith(u8, arg, "mut ")) mode = .mut;
                if (std.mem.startsWith(u8, arg, "own ")) mode = .own;
                if (mode != .borrow) arg = arg[4..];
                const t = try w.resolve(arg);
                try modes.append(diags.arena, mode);
                try args.append(diags.arena, t);
                if (t == .err) {
                    ok = false;
                    continue;
                }
                const at = w.partStart(arg);
                const name = try typeNameIn(diags.arena, w.types.typeSlice(), t, w.src);
                if (t.base().isUnion()) {
                    ok = false;
                    const v = t.base().unionValue();
                    try report(diags, w.src, at, "result-place", try diags.print("a parameter can't be {f}: a value or an error is only the return type of a function or the type of a local", .{diag.an(name)}), if (v == .void) "test the result before the call, and pass nothing" else try diags.print("take {f}, and test the result before the call", .{diag.an(try typeNameIn(diags.arena, w.types.typeSlice(), v, w.src))}));
                } else if (mode != .borrow and !w.src.in_std and w.types.capability(t) != null) {
                    // As a declaration's parameter (see `signature`).
                    ok = false;
                    const start = @intFromPtr(arg.ptr) - @intFromPtr(text.ptr) - 4;
                    try report(diags, w.src, w.partStart(written.items[written.items.len - 1]), "capability-mode", try capabilityMode(diags, "", mode == .mut), try diags.print("write `{s}{s}`", .{ text[0..start], text[start + 4 ..] }));
                } else if (w.types.ifaceIn(t)) |i| {
                    const iface = spelledIn(w.src, w.types.typeAt(i).src, w.types.typeAt(i).name);
                    if (t != Type.ofNamed(i)) {
                        ok = false;
                        try report(diags, w.src, at, "interface-place", try diags.print("a parameter can't be {f}: an interface is the whole of a parameter's type, a borrow of a value that implements `{s}`", .{ diag.an(name), iface }), try diags.print("take `{s}` itself, and pass the value it holds", .{iface}));
                    } else if (mode == .own) {
                        ok = false;
                        try report(diags, w.src, at, "not-built", try diags.print("an owned interface value, `own {s}`, is not built yet: an interface value is a borrow of a value that implements `{s}`", .{ iface, iface }), try diags.print("take it read-only, `{s}`, or `mut {s}`", .{ iface, iface }));
                    }
                } else if (mode == .own and w.types.funcOf(t) == null) {
                    // `own` on a function type holds a declared function, which may be kept.
                    // The whole type, without this `own `.
                    const start = @intFromPtr(arg.ptr) - @intFromPtr(text.ptr) - 4;
                    if (w.types.sliceItem(t)) |item| {
                        ok = false;
                        try report(diags, w.src, at, "not-built", try diags.print("a function type that takes items with `own`, `own {s}`, is not built yet", .{name}), try diags.print("take a list with `own`: `own List<{s}>`", .{try typeNameIn(diags.arena, w.types.typeSlice(), item, w.src)}));
                    } else if (w.types.primitive(t)) {
                        ok = false;
                        try Types.ownPlainAt(diags, w.src, at, try diags.print("`own` means nothing on {f}, which is copied without a word", .{diag.an(name)}), try diags.print("remove it: `{s}{s}`", .{ text[0..start], text[start + 4 ..] }));
                    } else {
                        // Whether a struct is plain data is known once the fields of every one are read.
                        const x: Types.OwnCheck = .{ .src = w.src, .at = at, .t = t, .text = text, .own_at = start };
                        if (!w.types.ready) {
                            try w.types.own_checks.append(w.types.arena, x);
                        } else if (!try w.types.ownPlain(x)) ok = false;
                    }
                }
            }
            // Ordinary parameters, then the capability, as a declaration's.
            if (ok and !w.src.in_std) {
                var highest: u8 = 0;
                const ranks = try diags.arena.alloc(u8, args.items.len);
                for (args.items, ranks) |t, *r| r.* = @intFromBool(w.types.capability(t) != null);
                for (ranks, 0..) |r, k| {
                    if (r >= highest) {
                        highest = r;
                        continue;
                    }
                    var fixed: std.ArrayList(u8) = .empty;
                    try fixed.appendSlice(diags.arena, "fn(");
                    var n: usize = 0;
                    for (0..2) |rank| for (written.items, ranks) |x, q| if (q == rank) {
                        try fixed.print(diags.arena, "{s}{s}", .{ if (n > 0) ", " else "", x });
                        n += 1;
                    };
                    try fixed.print(diags.arena, "{s}", .{text[close..]});
                    try report(diags, w.src, w.partStart(written.items[k]), "parameter-order", try diags.print("`{s}` comes after a capability in `{s}`: a function takes its capability last", .{ written.items[k], text }), try diags.print("write `{s}`, and each function given for it in that order", .{fixed.items}));
                    ok = false;
                    break;
                }
            }
            if (ok and !w.src.in_std) {
                var first: ?Capability = null;
                for (args.items, 0..) |t, k| {
                    const cap = w.types.capability(t) orelse continue;
                    if (first == null) {
                        first = cap;
                        continue;
                    }
                    if (first == .io and cap == .io) break; // keep the specific second-io fix below
                    try report(diags, w.src, w.partStart(written.items[k]), "second-capability", try diags.print("`{s}` takes more than one capability", .{text}), if (first != cap) "keep only `std::Io`, last, and derive `let cpu = io.cpu()` in the function" else "keep one `std::Cpu`, last; take a `std::Stop` before it if the function needs to narrow `cpu.until(stop)`");
                    ok = false;
                    break;
                }
            }
            // One `std::Io`, as a declaration's (see `oneIo`).
            if (ok and !w.src.in_std) {
                var ios: usize = 0;
                for (args.items, 0..) |t, k| if (w.types.capability(t) == .io) {
                    ios += 1;
                    if (ios < 2) continue;
                    var fixed: std.ArrayList(u8) = .empty;
                    try fixed.appendSlice(diags.arena, "fn(");
                    var n: usize = 0;
                    var placed = false;
                    for (written.items, args.items, 0..) |x, a, q| {
                        if (q == k) continue;
                        if (!placed and w.types.capability(a) != null) {
                            try fixed.print(diags.arena, "{s}std::Stop", .{if (n > 0) ", " else ""});
                            n += 1;
                            placed = true;
                        }
                        try fixed.print(diags.arena, "{s}{s}", .{ if (n > 0) ", " else "", x });
                        n += 1;
                    }
                    try fixed.print(diags.arena, "{s}", .{text[close..]});
                    try report(diags, w.src, w.partStart(written.items[k]), "second-io", try secondIoMessage(diags, try diags.print("{s}` in `{s}", .{ written.items[k], text })), try diags.print("take a `std::Stop` in its place, before the capabilities, `{s}`, and narrow `io` where a wait ends at it, `io.until(stop)`; for a time limit, take a `std::Duration` and pass `io.within(limit)`; a function that needs two worlds is two functions", .{fixed.items}));
                    ok = false;
                    break;
                };
            }
            if (close + 1 < text.len) {
                const ret_text = text[close + 2 ..];
                const at = w.partStart(ret_text);
                // C's and Zig's `void` for no result, as a function's own (`signature`).
                const r: Type = if (std.mem.eql(u8, ret_text, "void")) .err else try w.resolve(ret_text);
                if (std.mem.eql(u8, ret_text, "void")) {
                    ok = false;
                    const cut = if (at > 0 and w.src.text[at - 1] == ' ') at - 1 else at;
                    try diags.addEdit(w.src, at, "void-return", "there is no `void`: a function that returns nothing has no return type, and one that may fail writes the error type alone, as `!ParseError`", try diags.print("leave the return type out: `{s}`", .{text[0 .. close + 1]}), try diags.arena.dupe(diag.Piece, &.{.{ .start = cut, .end = at + @as(u32, "void".len), .text = "" }}));
                } else if (r == .err) {
                    ok = false;
                } else if (if (!w.src.in_std) w.types.capabilityIn(r) else null) |cap| {
                    ok = false;
                    try capabilityPlace(diags, w.src, w.types, at, r, cap, .ret);
                } else if (w.types.ifaceIn(r)) |i| {
                    ok = false;
                    const iface = spelledIn(w.src, w.types.typeAt(i).src, w.types.typeAt(i).name);
                    try report(diags, w.src, at, "interface-place", try diags.print("a function can't return {f}: an interface value is a borrow of a value that implements `{s}`, which ends with the call it is passed to", .{ diag.an(try typeNameIn(diags.arena, w.types.typeSlice(), r, w.src)), iface }), try diags.print("return the type that implements `{s}`", .{iface}));
                } else if (w.types.sliceIn(r)) |of| {
                    // No function could be given for it: one that returns a slice names the
                    // parameter it lies in, and a function type names none.
                    ok = false;
                    try report(diags, w.src, at, "slice-return", try diags.print("a function type can't return a slice, `{s}`: a function returns one only inside a parameter that `in` names, and a function type names no parameters", .{ret_text}), try sliceReturnOwner(diags, w.src, w.types, r, of));
                }
                try args.append(diags.arena, r);
            }
            if (!ok) return .err;
            return w.types.function(.{ .modes = modes.items, .ret = close + 1 < text.len }, args.items);
        }

        /// `export fn(T, mut U) R`, a C function pointer's type of a package's, written `text`
        /// (`fn_pointers.zig`).
        pub fn exportFn(w: *W, text: []const u8) !Type {
            const f = try w.func(text["export ".len..]);
            if (f == .err) return .err;
            return @import("fn_pointers.zig").written(w.diags, w.src, w.types, w.partStart(text), text, f);
        }

        /// `?(t)`, written `text`, with `q` its `?`s: an optional of a `T!E`, which no type
        /// holds. Reports it.
        fn optionalResult(w: *W, text: []const u8, q: []const u8, t: Type) !Type {
            const diags = w.diags;
            const types = w.types.typeSlice();
            const v = t.unionValue();
            const e_name = try typeNameIn(diags.arena, types, t.unionError(), w.src);
            const fix = if (v == .void)
                try diags.print("write `!{s}` where nothing and success are one outcome; to tell the three apart, return an enum with a variant for each", .{e_name})
            else
                try diags.print("write `{s}{s}!{s}`, nothing, a value or an error, whose error is tested first", .{ q, try typeNameIn(diags.arena, types, v, w.src), e_name });
            try report(diags, w.src, w.innerStart(text) orelse w.whole.start, "result-place", try diags.print("an optional can't hold `{s}`: a value or an error is only the return type of a function or the type of a local", .{try typeNameIn(diags.arena, types, t, w.src)}), fix);
            return .err;
        }

        /// `value!err`, written `text`, or `!err`, with no value.
        pub fn result(w: *W, text: []const u8, value_text: []const u8, err_text: []const u8) !Type {
            const v: Type = if (value_text.len == 0) .void else try w.resolve(value_text);
            const e = try w.resolve(err_text);
            if (v == .err or e == .err) return .err;
            const diags = w.diags;
            const at = w.whole.start;
            const v_name = try typeNameIn(diags.arena, w.types.typeSlice(), v, w.src);
            const e_name = try typeNameIn(diags.arena, w.types.typeSlice(), e, w.src);
            if (!w.isError(e)) {
                if (value_text.len == 0 and w.types.iface(e) == null) {
                    // Zig's `!u8`: no error type is inferred.
                    const fixed = try diags.print("{s}!E", .{e_name});
                    // A struct or an enum of the program may be the error, undeclared.
                    const declare = if (e.namedIndex()) |i| (if (w.types.typeAt(i).src.in_std) "" else try diags.print("; or, if `{s}` is the error, declare it one: `{s} {s} implements std::Error {{`", .{ e_name, if (w.types.typeAt(i).isEnum()) "enum" else "struct", ownName(w.types.typeAt(i).*) })) else "";
                    try report(diags, w.src, at, "error-order", try diags.print("`{s}` has no error type: the value comes before `!` and the error type after it, and no error type is inferred", .{text}), try diags.print("write `{s}`, with `E` the error type the function fails with{s}", .{ fixed, declare }));
                } else if (w.isError(v)) {
                    const fixed = try resultSpelling(diags.arena, e, e_name, v_name);
                    try report(diags, w.src, at, "error-order", try diags.print("`{s}` has the error type first: the value comes before `!`, and the error type after it", .{text}), try diags.print("write `{s}`", .{fixed}));
                } else if (w.types.iface(e)) |it| {
                    const message = if (it.errors)
                        "`std::Error` is the interface every error type implements, not an error type: the right of `!` is one error type, and there is no catch-all error type"
                    else
                        try diags.print("`{s}` is an interface, not an error type, so it can't be on the right of `!`", .{e_name});
                    try report(diags, w.src, w.partStart(err_text), "error-type", message, "put the error type the function fails with after `!`, an enum or a struct that declares `implements std::Error`, as in `enum ParseError implements std::Error { … }`; in a generic function, a type parameter it constrains, as `E` with `<E: std::Error>`");
                } else if (e.namedIndex()) |i| {
                    const s = w.types.typeAt(i).*;
                    try report(diags, w.src, w.partStart(err_text), "error-type", try diags.print("`{s}` is not an error type, so it can't be on the right of `!`", .{try namedIn(diags.arena, w.types.typeSlice(), s, w.src)}), try diags.print("declare it an error type, `{s} {s} implements std::Error {{`, or put an error type after `!`", .{ if (s.isEnum()) "enum" else "struct", ownName(s) }));
                } else if (e.isOptional() and w.isError(e.base())) {
                    const fixed = try resultSpelling(diags.arena, v, v_name, try typeNameIn(diags.arena, w.types.typeSlice(), e.base(), w.src));
                    try report(diags, w.src, w.partStart(err_text), "error-type", try diags.print("`{s}` is an optional, not an error type, so it can't be on the right of `!`: where there is an error, it is never null", .{e_name}), try diags.print("write `{s}`", .{fixed}));
                } else {
                    try report(diags, w.src, w.partStart(err_text), "error-type", try diags.print("`{s}` is not an error type, so it can't be on the right of `!`", .{e_name}), "an error type is an enum or a struct that declares `implements std::Error`, as in `enum ParseError implements std::Error { … }`");
                }
                return .err;
            }
            if (w.isError(v)) {
                try report(diags, w.src, at, "error-type", try diags.print("`{s}` is an error type, so it can't be the value before `!`", .{v_name}), "a function that fails with one error or another returns one error type that holds both: an enum with a variant for each");
                return .err;
            }
            if (v.base().isUnion()) {
                try report(diags, w.src, at, "nested-error", try diags.print("the value before `!` can't be {f} itself", .{diag.an(v_name)}), "give one error type after `!`, with a variant for each kind of error");
                return .err;
            }
            return Type.errorUnion(v, e);
        }

        /// `t`, the type `rest`, a `c::` name, stands for, written `text` with its `?`s: an
        /// error for a C struct that isn't built anywhere but right after a `*`, `pointed`,
        /// and for C's pointer under a typedef's name, `c::gzFile`, with a `?`, which it
        /// holds already (design/c-abi.md, Being called from C).
        fn cNamed(w: *W, text: []const u8, rest: []const u8, t: Type, pointed: bool) !Type {
            const at = w.innerStart(rest) orelse w.partStart(rest);
            if (!pointed) if (c_structs.unbuilt(w.types.typeSlice(), t)) |why| {
                try report(w.diags, w.src, at, "not-built", try w.diags.print("{s} not built yet", .{why}), try w.diags.print("hold the pointer C hands over: `?Ptr<{s}>`, null where C gives none", .{rest}));
                return .err;
            };
            if (text.len > rest.len and t.isOptional() and w.types.pointee(t.item()) != null) {
                const start = w.innerStart(text) orelse at;
                try reportSpan(w.diags, w.src, start, .{ start, start + @as(u32, @intCast(text.len)) }, "optional-pointer", try w.diags.print("`{s}` is C's pointer under its name, and may be null as C's pointer may, so it takes no `?`", .{rest}), rest);
                return .err;
            }
            return t;
        }

        fn isError(w: *W, t: Type) bool {
            const i = t.namedIndex() orelse return false;
            return w.types.typeAt(i).is_error;
        }

        /// Whether `written`, a raw pointer to `to` in a package's source, is a pointer to a
        /// type C can't read, where another language's pointer meant a value, as `Ptr<Tree>` for
        /// a field that holds a tree elsewhere. Reports it if so. C reads a number, a
        /// `bool`, a raw pointer, an `export struct` and what an `AnyPtr` points to; a type parameter stands
        /// for any of them (provisional, design/memory.md, Raw pointers).
        fn valueMeant(w: *W, q: []const u8, written: []const u8, to: Type) !bool {
            if (w.src.in_std or cReads(w.types.typeSlice(), to)) return false;
            const shown = try typeNameIn(w.diags.arena, w.types.typeSlice(), to, w.src);
            const at = w.innerStart(written) orelse w.partStart(written);
            if (w.at == .field) {
                try report(w.diags, w.src, at, "pointer-type", try w.diags.print("a field doesn't hold a raw pointer to {f}: a raw pointer, `Ptr<T>`, is for C, which can't read {f}, and a field that holds its value elsewhere is marked `indirect`", .{ diag.an(shown), diag.an(shown) }), try w.diags.print("write `indirect {s}{s}` for the field's type", .{ q, shown }));
            } else {
                try report(w.diags, w.src, at, "pointer-type", try w.diags.print("a raw pointer, `{s}{s}`, is for C, which can't read {f}: a value is passed and returned as itself", .{ q, written, diag.an(shown) }), try w.diags.print("write `{s}{s}`", .{ q, shown }));
            }
            return true;
        }

        /// Where `part`, a slice of the whole type's text, starts in the source, as the inner
        /// `[_]u8` of `[_][_]u8`, whose length `partStart` would find in the outer array.
        /// Null for text the type's spelling doesn't hold.
        fn innerStart(w: *W, part: []const u8) ?u32 {
            const base = @intFromPtr(w.whole.text.ptr);
            const at = @intFromPtr(part.ptr);
            if (at < base or at + part.len > base + w.whole.text.len) return null;
            return w.whole.start + @as(u32, @intCast(at - base));
        }

        /// The offset of `name`, a part of the whole type, in the source.
        fn partStart(w: *W, name: []const u8) u32 {
            const text = w.src.text;
            var i: usize = w.whole.start;
            while (std.mem.indexOfPos(u8, text, i, name)) |k| : (i = k + 1) {
                const end = k + name.len;
                if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) continue;
                if (k > 0 and (std.ascii.isAlphanumeric(text[k - 1]) or text[k - 1] == '_')) continue;
                return @intCast(k);
            }
            return w.whole.start;
        }
    };
}

/// The number of type arguments in `inner`, the text between a name's `<` and `>`.
fn argCount(inner: []const u8) usize {
    var n: usize = 1;
    var depth: usize = 0;
    for (inner) |ch| switch (ch) {
        '<', '(' => depth += 1,
        '>', ')' => depth -= 1,
        ',' => if (depth == 0) {
            n += 1;
        },
        else => {},
    };
    return n;
}

/// Whether `text`, a type that starts with `[`, is a slice or an array of function values,
/// after any `[…]` and `?`: the function type's return type holds a `!` after it.
fn bracketsOfFn(text: []const u8) bool {
    var rest = text;
    while (rest.len > 0) {
        if (rest[0] == '?') {
            rest = rest[1..];
        } else if (rest[0] == '[') {
            rest = rest[(std.mem.indexOfScalar(u8, rest, ']') orelse return false) + 1 ..];
        } else break;
    }
    return std.mem.startsWith(u8, rest, "fn(");
}

/// The offset of the `!` of a type's spelling outside parentheses, if it has one.
pub fn topBang(text: []const u8) ?usize {
    var depth: usize = 0;
    for (text, 0..) |ch, k| switch (ch) {
        '(', '<' => depth += 1,
        ')', '>' => depth -= 1,
        '!' => if (depth == 0) return k,
        else => {},
    };
    return null;
}

/// A side of `!` without the parentheses around the whole of it.
fn unparen(text: []const u8) []const u8 {
    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return text;
    var depth: usize = 0;
    for (text, 0..) |ch, k| switch (ch) {
        '(' => depth += 1,
        ')' => {
            depth -= 1;
            if (depth == 0 and k + 1 < text.len) return text;
        },
        else => {},
    };
    return text[1 .. text.len - 1];
}

/// Reports `Self`, written `name` where it names nothing: outside an interface, or in
/// one (`in_interface`) other than as the type of the value a function is declared on.
pub fn selfType(diags: *diag.List, src: *const diag.Source, name: ast.Name, in_interface: ?[]const u8, on_self: bool) !void {
    if (in_interface) |iface| if (on_self) return report(diags, src, name.start, "not-built", self_result, try diags.print("name a concrete type here; a function that takes a value of the type that implements `{s}` is declared on that value, as `fn (x: Self).f(…)`", .{iface}));
    if (in_interface) |iface| return report(diags, src, name.start, "not-built", "`Self` beside the value a function of an interface is declared on, as a parameter's type or the result's, is not built yet", try diags.print("name a concrete type; a function that takes two values of one type that implements `{s}` is a plain function with a type parameter, as `fn same<T: {s}>(a: T, b: T) bool`", .{ iface, iface }));
    try report(diags, src, name.start, "self-type", self_outside, "name the type itself, as `Point` in `fn (p: Point).len() u32` or `fn Point.new() Point`");
}

/// The error of `Self` outside an interface, wherever it is written.
const self_outside = "`Self` names the type that implements an interface, and only inside the interface, as in `fn (x: Self).f(…)` or `fn Self.f(…) Self` there: outside one it names no type";

/// Reports `Self` as the type function `f` outside an interface is attached to, as
/// `fn Self.new()` or `fn (x: Self).f()`. `known` is the type its result names, as `Order`
/// in `fn Self.new() Order`, which the fix writes for each `Self` of the function, its body's
/// too (which get no error of their own); with none, the fix names an example.
pub fn selfOwner(diags: *diag.List, src: *const diag.Source, f: ast.Fn, known: ?[]const u8) !void {
    const o = f.owner.?;
    const into = known orelse "Point";
    const to = @min(@as(usize, f.end) + 1, src.text.len);
    // Read as tokens, so a string's or a comment's `Self` stays as it is.
    const tokens = (try lexer.tokenize(diags.arena, src.text[f.start..to])).tokens;
    var edit: std.ArrayList(diag.Piece) = .empty;
    // The header, to the body's `{`, with each `Self` replaced: shown on one line.
    var header: std.ArrayList(u8) = .empty;
    var from: usize = f.start;
    var header_end: ?usize = null;
    for (tokens) |t| {
        const at = f.start + t.start;
        if (t.tag == .l_brace and header_end == null) header_end = at;
        if (t.tag != .keyword or !std.mem.eql(u8, src.text[at .. f.start + t.end], "Self")) continue;
        try edit.append(diags.arena, .{ .start = @intCast(at), .end = @intCast(at + "Self".len), .text = into });
        if (header_end != null) continue;
        try header.appendSlice(diags.arena, src.text[from..at]);
        try header.appendSlice(diags.arena, into);
        from = at + "Self".len;
    }
    try header.appendSlice(diags.arena, src.text[from .. header_end orelse to]);
    // A header written on several lines, as `(\n    a: u32,\n)`, is shown as `(a: u32)`.
    var fixed: std.ArrayList(u8) = .empty;
    const h = header.items;
    var k: usize = 0;
    while (k < h.len) {
        if (h[k] != ' ' and h[k] != '\n') {
            try fixed.append(diags.arena, h[k]);
            k += 1;
            continue;
        }
        var next = k;
        var broken = false;
        while (next < h.len and (h[next] == ' ' or h[next] == '\n')) : (next += 1) broken = broken or h[next] == '\n';
        if (next == h.len) break;
        if (!broken) {
            try fixed.appendSlice(diags.arena, h[k..next]);
        } else {
            const last = if (fixed.items.len > 0) fixed.items[fixed.items.len - 1] else '(';
            if (last == ',' and h[next] == ')') {
                fixed.items.len -= 1;
            } else if (last != '(' and h[next] != ')') try fixed.append(diags.arena, ' ');
        }
        k = next;
    }
    if (known) |t|
        try diags.addEdit(src, o.start, "self-type", self_outside, try diags.print("attach `{s}` to `{s}`, the type it returns: `{s}`", .{ f.name.text, t, fixed.items }), edit.items)
    else
        try report(diags, src, o.start, "self-type", self_outside, try diags.print("write the type `{s}` belongs to for `Self`, as in `{s}` for a `struct Point`", .{ f.name.text, fixed.items }));
}

/// Where `text` writes the word `Self`, by offset.
pub fn selfWord(text: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "Self")) |k| : (from = k + 1) {
        const before = k == 0 or !(std.ascii.isAlphanumeric(text[k - 1]) or text[k - 1] == '_');
        const end = k + "Self".len;
        const after = end == text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '_');
        if (before and after) return k;
    }
    return null;
}

/// The error of `Self` in a function an interface requires of the type itself, but as its
/// result.
pub const self_result = "`Self` in a function an interface requires of the type itself, `fn Self.f(…)`, is written only as its result, `Self` or `Self!E`: anywhere else it is not built yet";

/// Whether a file `src` sees type `s`: one it sees as its own (`seesOwn`), or `pub`.
pub fn seesType(src: *const diag.Source, s: TypeInfo) bool {
    return s.public or s.param or seesOwn(src, s.src);
}

/// Reports `name`, which names type `s` of another module, with no `pub`.
pub fn privateType(diags: *diag.List, types: Infos, src: *const diag.Source, name: ast.Name, s: TypeInfo) !void {
    const fix = if (s.src.in_std and std.mem.eql(u8, s.src.module, "std")) fix: {
        var near: Nearest = .{ .name = lastName(s.name) };
        nearStdTypes(&near, types);
        break :fix try near.fix(diags.arena);
    } else if (s.src.in_std or ofDep(s.src)) fix: {
        // A dependency's code is its author's, and a module of `std`'s is `std`'s: the fix
        // is what it gives.
        var list: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (allInfos(types), [_]usize{ 0, types.frozen.len }) |rows, offset| for (rows, offset..) |t, k| if (t.public and t.isDecl(@intCast(k)) and sameModule(t.src, s.src)) {
            try list.print(diags.arena, "{s}`{s}`", .{ if (count == 0) "" else ", ", spelledIn(src, t.src, t.name) });
            count += 1;
        };
        break :fix if (count == 0) try diags.print("`{s}` marks no type `pub`: use its functions", .{moduleName(s.src)}) else try diags.print("use a type `{s}` marks `pub`: {s}", .{ moduleName(s.src), list.items });
    } else try diags.print("write `pub` before its declaration, at {s}:{d}", .{ s.src.name, s.line });
    // `std` isn't the writer's to change, so its message names no missing `pub`.
    const message = if (s.src.in_std)
        try diags.print("`{s}` is `std`'s own, and a program can't name it", .{s.name})
    else
        try diags.print("`{s}` has no `pub`, so only its own module, `{s}`, sees it", .{ spelledIn(src, s.src, s.name), moduleName(s.src) });
    try report(diags, src, name.start, "private", message, fix);
}

/// The path of the module of the file `src`, as an import writes it, for a message.
pub fn moduleName(src: *const diag.Source) []const u8 {
    return if (src.module.len == 0) "this module" else src.module;
}

pub fn testOnlyType(diags: *diag.List, src: *const diag.Source, name: ast.Name, s: TypeInfo) !void {
    try report(diags, src, name.start, "test-only", try diags.print("`{s}` is declared in the test file {s}, and an ordinary file can't use what a test file declares", .{ spelledIn(src, s.src, s.name), s.src.name }), try diags.print("move `{s}` to an ordinary file of the module", .{spelledIn(src, s.src, s.name)}));
}

/// The module other than `file`'s that declares a type `name` with `pub` the file may import,
/// as `shop::money` for `Price`: the first the file imports, else the first. `map` is the
/// table's types by name (see `typeIndex`).
pub fn otherModuleType(file: *const FileScope, map: *const @import("tables.zig").Names, types: Infos, name: []const u8) ?u32 {
    const modules = file.modules;
    var found: ?u32 = null;
    var buf: [256]u8 = undefined;
    for (0..modules.paths.len) |k| {
        const m: u32 = @intCast(k);
        if (modules.stdOnly(m) or modules.ofFile(file.src) == m or !canImport(file.src, modules, m)) continue;
        const prefix = modules.prefixes[m];
        const i = map.get(if (prefix.len == 0) name else std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, name }) catch continue) orelse continue;
        if (!infoAt(types, i).public or (infoAt(types, i).in_test_file and !file.is_test_file)) continue;
        if (file.imported(m)) return m;
        if (found == null) found = m;
    }
    return found;
}

/// Reports `name`, written in `file`, which names no type. `arity` is the number of type
/// arguments written after it, for the declaration a fix shows. `map` and `all` are the
/// table's types, by name and in order; `nominal` selects the declared ones.
pub fn unknownType(diags: *diag.List, file: *const FileScope, name: ast.Name, arity: usize, nominal: @import("tables.zig").Runs, map: *const @import("tables.zig").Names, all: Infos) !void {
    // A type whose declaration failed to parse: that error is the use's.
    if (file.erred(name.text)) return;
    const src = file.src;
    // Whether the file imports `std`, for a fix that names `std::HandleMap`.
    const std_imported = file.imported(Modules.root);
    if (try typeHabit(diags, src, name, std_imported)) return;
    // Another module's type, written bare, as Python's `from … import` or Rust's `use` lets
    // a name be: `Price` for `money::Price`.
    if (otherModuleType(file, map, all, name.text)) |m| {
        const bind = try file.fixModule(diags.arena, m);
        const written = try diags.print("{s}::{s}", .{ bind.name, name.text });
        var pieces: std.ArrayList(diag.Piece) = .empty;
        try pieces.append(diags.arena, .{ .start = name.start, .end = @intCast(name.start + name.text.len), .text = written });
        if (try bind.importLine(diags.arena)) |line| try pieces.append(diags.arena, try file.importPiece(diags.arena, line));
        return diags.addEdit(src, name.start, "unknown-type", try diags.print("there is no type `{s}` in this module, and `{s}` has one", .{ name.text, file.modules.path(m) }), try diags.print("write `{s}`{s}", .{ written, try bind.hint(diags.arena) }), pieces.items);
    }
    if (std.mem.eql(u8, name.text, "OpenOptions")) {
        const io = @import("habits/io.zig");
        return report(diags, src, name.start, "unknown-type", io.open_options_why, try io.openOptionsFix(file, diags.arena));
    }
    var near: Nearest = .{ .name = name.text };
    const types = all.until(nominal.end).local;
    nearStdTypes(&near, all.until(if (nominal.start == 0) nominal.end else nominal.prefix_end));
    // This module's own types, each name once: a second type of one name has an error of
    // its own. Named only when no name is near: one close name is what the writer needs.
    var own: std.ArrayList([]const u8) = .empty;
    for (types) |s| if (sameModule(src, s.src)) {
        const short = lastName(s.name);
        near.add(short, short);
        if (s.iface == null and !isOneOf(short, own.items)) try own.append(diags.arena, short);
    };
    const message = try diags.print("there is no type `{s}`", .{name.text});
    if (try near.fix(diags.arena)) |f| return report(diags, src, name.start, "unknown-type", message, f);
    var fix: std.ArrayList(u8) = .empty;
    if (own.items.len > 0) {
        try fix.appendSlice(diags.arena, "this module's types: ");
        for (own.items, 0..) |n, i| try fix.print(diags.arena, "{s}`{s}`", .{ if (i == 0) "" else if (i + 1 == own.items.len) " and " else ", ", n });
    } else if (ast.isTypeShaped(name.text)) {
        try fix.print(diags.arena, "declare it, as in `{s}`", .{try structExample(diags.arena, name.text, arity)});
    }
    try report(diags, src, name.start, "unknown-type", message, if (fix.items.len > 0) fix.items else null);
}

/// A declaration of a struct `name` that takes `arity` type parameters, for a fix:
/// `struct Widget<T> { … }`, `struct Pair<A, B> { … }`, `struct Point { … }`.
pub fn structExample(arena: std.mem.Allocator, name: []const u8, arity: usize) ![]const u8 {
    if (arity == 0) return std.fmt.allocPrint(arena, "struct {s} {{ … }}", .{name});
    if (arity == 1) return std.fmt.allocPrint(arena, "struct {s}<T> {{ … }}", .{name});
    var params: std.ArrayList(u8) = .empty;
    for (0..@min(arity, 26)) |k| try params.print(arena, "{s}{c}", .{ if (k == 0) "" else ", ", @as(u8, @intCast('A' + k)) });
    return std.fmt.allocPrint(arena, "struct {s}<{s}> {{ … }}", .{ name, params.items });
}

/// The number of type arguments `text`, a type as written, gives its name: 2 for
/// `Pair<u32, List<u8>>`, 0 for `Point`.
pub fn typeArity(text: []const u8) usize {
    const open = std.mem.indexOfScalar(u8, text, '<') orelse return 0;
    var depth: usize = 0;
    var commas: usize = 0;
    for (text[open..]) |ch| switch (ch) {
        '<', '(', '[' => depth += 1,
        '>', ')', ']' => depth -|= 1,
        ',' => if (depth == 1) {
            commas += 1;
        },
        else => {},
    };
    return commas + 1;
}

test typeArity {
    try std.testing.expectEqual(@as(usize, 0), typeArity("Point"));
    try std.testing.expectEqual(@as(usize, 1), typeArity("Widget<u32>"));
    try std.testing.expectEqual(@as(usize, 2), typeArity("Pair<u32, Map<u8, fn(u8, u8) u8>>"));
}

/// Reports `name` and gives true when it is another language's name for a type: `HashSet`
/// for `Set`, `Vec` for `List`, `float` for `f32`. One table for a type and for a type
/// named in an expression, as `HashSet<u32>.new()`. `std_imported` as `unknownType`'s.
pub fn typeHabit(diags: *diag.List, src: *const diag.Source, name: ast.Name, std_imported: bool) !bool {
    const byte_order = @import("habits/byte_order.zig");
    if (byte_order.isThreeBytes(name.text)) {
        const fix = if (std.mem.eql(u8, name.text, "i24"))
            "use `i32` to hold the number; for a big-endian field, check the signed 24-bit range and use the last three bytes of `i32.to_big_endian(n)`"
        else
            "use `u32` to hold the number; for a big-endian field, check that it fits in 24 bits and use the last three bytes of `u32.to_big_endian(n)`";
        try report(diags, src, name.start, "unknown-type", "there is no three-byte number type", fix);
        return true;
    }
    // A TLS library's type, as Rust's `TlsStream` or OpenSSL's `SslContext`.
    if (TlsHabit.ofBare(name.text)) |kind| {
        try report(diags, src, name.start, "unknown-type", try kind.message(diags.arena, name.text), kind.fix());
        return true;
    }
    const fix = type_habits.findType(.bare, name.text) orelse return false;
    try reportTypeHabit(diags, src, name, fix, std_imported);
    return true;
}

fn reportTypeHabit(diags: *diag.List, src: *const diag.Source, name: ast.Name, fix: type_habits.TypeFix, std_imported: bool) !void {
    const message = if (fix.why) |why|
        if (fix.in_module)
            try diags.print("there is no type `{s}` in this module: {s}", .{ name.text, why })
        else
            try diags.print("there is no type `{s}`: {s}", .{ name.text, why })
    else
        try diags.print("there is no type `{s}`", .{name.text});
    if (fix.action == .replace and (!fix.needs_std or std_imported))
        return reportName(diags, src, name, "unknown-type", message, fix.action.replace);
    return report(diags, src, name.start, "unknown-type", message, try fix.words(diags.arena, std_imported));
}

/// Writes ``a``, ``a` and `b``, or ``a`, `b` and `c``, from the `name` of each item.
pub fn writeNames(arena: Allocator, out: *std.ArrayList(u8), items: anytype) !void {
    for (items, 0..) |item, i| {
        const sep = if (i == 0) "" else if (i + 1 == items.len) " and " else ", ";
        try out.print(arena, "{s}`{s}`", .{ sep, item.name });
    }
}

/// The type a type name in a body names, as in `let p: Point = …`. Reports a name that
/// is not a type, or a struct of a test file named in an ordinary file.
pub fn resolveType(c: *Checker, written: ast.Name) !Type {
    return resolveTypeOver(c, written, null);
}

/// `resolveType`, for a type given for a literal of `hole` items, which `[_]` stands for.
pub fn resolveTypeOver(c: *Checker, written: ast.Name, hole: ?u64) !Type {
    return resolveLocalType(c, written, .{ .hole = hole });
}

pub fn resolveLocalType(c: *Checker, written: ast.Name, options: ResolveOptions) !Type {
    const Names = struct {
        c: *Checker,
        diagnostics: NameDiagnostics,

        pub fn named(n: @This(), name: ast.Name, args: ?TypeArgs, decl: *?NamedDecl) !Type {
            if (try scoped(n.c.diags, n.c.src, typeScope(n.c), name, args)) |t| return t;
            if (Type.fromName(name.text)) |t| return t;
            if (std.mem.eql(u8, name.text, "Self")) {
                try selfType(n.c.diags, n.c.src, name, null, false);
                return .err;
            }
            if (std.mem.startsWith(u8, name.text, "c::")) return cWritten(n.c.diags, n.c.src, n.c.file, n.c.table.list, name, null);
            if (std.mem.indexOf(u8, name.text, "::")) |k| if (n.c.file.lookup(name.text[0..k])) |m| if (n.c.file.stdBuiltin(name.text) == null) try n.c.names.append(n.c.arena, m);
            if (try moduleType(n.c.diags, n.c.file, name, n.diagnostics, &n.c.table.type_by_name, n.c.table.types())) |t| return t;
            if (n.c.table.findType(n.c.file, name.text)) |i| {
                if (try useType(n.c, i, name, n.diagnostics) == .err) return .err;
                const alias = if (args == null) n.c.table.typeAt(i).alias else null;
                decl.* = .{ .index = i, .alias = alias != null };
                if (alias) |a| {
                    if (n.c.table.resolving) |r| return r.resolveAlias(i, n.c.src, name);
                    return a.target;
                }
                return withArgs(n.c.diags, n.c.src, n.c.table.list, name, i, args, n.c.type_hint);
            }
            if (n.diagnostics != .speculative) try unknownType(n.c.diags, n.c.file, name, if (args) |a| a.texts.len else 0, n.c.table.nominal, &n.c.table.type_by_name, n.c.table.types());
            return .err;
        }

        fn length(n: @This(), name: ast.Name) !?Length {
            if (n.c.findLocal(name.text) != null) {
                try n.c.report(name.start, "array-length", try n.c.print("`{s}` is a local, known only as the program runs, and the length of an array is known before it runs: an integer literal or a constant", .{name.text}), try n.c.print("for a length known only as the program runs, hold the items in a `List`, as `List<T>.filled({s}, x)`", .{name.text}));
                return .{ .value = null, .type = .err };
            }
            const k = n.c.findConst(name.text) orelse return null;
            return try lengthOf(n.c, name, k);
        }
    };
    return resolveWritten(c.diags, c.src, c.table.list, written, .local, Names{ .c = c, .diagnostics = options.name_diagnostics }, options);
}

/// The value of constant `k`, named `name` as the length of an array, and its type.
pub fn lengthOf(c: *Checker, name: ast.Name, k: u32) !Length {
    const e: ast.Expr = .{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .kind = .{ .name = name.text } };
    const v = try c.constRead(&e, k);
    if (v.type == .err or v.kind != .int) return .{ .value = null, .type = v.type };
    return .{ .value = v.kind.int, .type = v.type, .declaration = k };
}

/// Whether `text` names a type: a struct, an enum or a type parameter, with type
/// arguments after it or not, as `Pair` or `Pair<u32, u8>`.
pub fn namesType(c: *Checker, written: []const u8) bool {
    if (isArrayType(written)) return true;
    const base = written[0 .. std.mem.indexOfScalar(u8, written, '<') orelse written.len];
    for (typeScope(c)) |p| if (std.mem.eql(u8, p.name, base)) return true;
    return c.table.findType(c.file, base) != null;
}

/// A primitive type qualifier, including an alias, for numeric members and constants.
pub fn primitiveNamed(c: *Checker, object: *const ast.Expr) error{OutOfMemory}!?Type {
    if (object.kind != .name) return null;
    const name = object.kind.name;
    if (Type.fromName(name)) |t| return t;
    if (c.findLocal(name) != null) return null;
    const i = c.table.findType(c.file, name) orelse return null;
    if (c.table.typeAt(i).alias == null) return null;
    const t = try resolveType(c, .{ .text = name, .start = object.start });
    return if (t.isNumber() or t.isLanes() or t == .bool or t == .err) t else null;
}

/// For comparisons only; fixes keep using the spelling appropriate to the edit.
pub fn typeAt(c: *Checker, t: Type, src: *const diag.Source, start: ?u32) !TypeText {
    return .{ .resolved = try c.tn(t), .written = spelling(c, src, start) };
}

const AliasSpelling = @import("types.zig").AliasSpelling;

pub fn aliasSpelling(c: *Checker, src: *const diag.Source, start: ?u32) ?AliasSpelling {
    return c.table.list.type_spellings.get(.{ .src = src, .start = start orelse return null });
}

fn spelling(c: *Checker, src: *const diag.Source, start: ?u32) ?[]const u8 {
    return (aliasSpelling(c, src, start) orelse return null).text;
}

pub fn localType(c: *Checker, t: Type, l: Checker.LocalDecl) !TypeText {
    return typeAt(c, t, c.src, if (t == l.type) l.start else null);
}

/// A declared function used as a value, as a function type, without losing aliases
/// that were written for its parameters or result.
pub fn signatureType(c: *Checker, t: Type, sig: Signature) !TypeText {
    var text = try typeAt(c, t, c.src, null);
    if (!c.table.list.type_spellings.any()) return text;
    const info = c.table.typeAt(t.namedIndex() orelse return text).*;
    const f = info.func orelse return text;
    const ret = spelling(c, sig.src, sig.ret_at);
    const has_alias = for (sig.params) |p| {
        if (spelling(c, sig.src, p.start) != null) break true;
    } else ret != null;
    if (!has_alias) return text;
    const parts = try c.arena.alloc(?[]const u8, info.args.len);
    for (sig.params, parts[0..f.modes.len]) |p, *part| part.* = spelling(c, sig.src, p.start);
    if (f.ret) parts[f.modes.len] = ret;
    text.written = try functionName(c.arena, c.table.types(), f, info.args, c.src, parts);
    return text;
}

/// The written type of the declaration a checked value reads.
pub fn valueSpelling(c: *Checker, v: *const C.Expr) ?AliasSpelling {
    const ts = c.table.list;
    if (!ts.type_spellings.any()) return null;
    if (ts.constant_spellings.get(v)) |name| return name;
    switch (v.kind) {
        .local, .moved => |i| {
            const l = c.locals.items[i];
            return aliasSpelling(c, c.src, if (v.type == l.type) l.start else null);
        },
        .call => |call| if (call.through == null) {
            const sig = c.table.sigAt(call.func).*;
            return aliasSpelling(c, sig.src, sig.ret_at);
        },
        .field => |f| if (f.object.type.base().namedIndex()) |i| {
            const info = c.table.typeAt(i).*;
            const record = if (f.arm) |arm| info.variantRecord(arm.index) else info.record();
            return aliasSpelling(c, info.src, record.fields[f.index].start);
        },
        .taken => |x| return partSpelling(c, c.locals.items[x.local].type, x.path),
        .taken_from => |x| return partSpelling(c, x.object.type, x.path),
        else => {},
    }
    return null;
}

/// Keeps the written alias on a conversion, built-in constructor or type constant.
pub fn noteTypeQualifier(c: *Checker, v: *C.Expr, e: *const ast.Expr) !void {
    if (v.type == .err) return;
    const start = switch (e.kind) {
        .call => |call| call.callee.start,
        .path_call => e.start,
        .method_call, .field => object: {
            const object = if (e.kind == .field) e.kind.field.object else e.kind.method_call.object;
            const x = object.stripParens();
            if (x.kind != .name and !(x.kind == .path_call and x.kind.path_call.value)) return;
            break :object x.start;
        },
        else => return,
    };
    const alias = (aliasSpelling(c, c.src, start) orelse return).declaration orelse return;
    if (c.table.typeAt(alias).alias.?.target == v.type) try c.expr_aliases.put(c.scratchAlloc(), v, alias);
}

/// A checked scalar or lane operator, with its operands' common alias if it preserves
/// their type. Comparisons never inherit a spelling, even on `bool` or masks.
pub fn newOperator(c: *Checker, ty: Type, kind: C.Expr.Kind) !*C.Expr {
    const result = try c.new(ty, kind);
    return switch (kind) {
        .binary => |b| if (b.op.isComparison()) result else operatorAlias(c, result, &.{ b.lhs, b.rhs }),
        .neg => |n| operatorAlias(c, result, &.{n.operand}),
        .not, .bit_not => |operand| operatorAlias(c, result, &.{operand}),
        else => unreachable,
    };
}

/// Record the common alias of the source operands, including when time arithmetic
/// builds the result from lowered nanosecond operations.
pub fn operatorAlias(c: *Checker, result: *C.Expr, operands: []const *C.Expr) !*C.Expr {
    if (!c.table.list.type_spellings.any()) return result;
    const alias = valueAlias(c, operands[0], result.type) orelse return result;
    for (operands[1..]) |operand| if (valueAlias(c, operand, result.type) != alias) return result;
    try c.expr_aliases.put(c.scratchAlloc(), result, alias);
    return result;
}

fn valueAlias(c: *Checker, v: *const C.Expr, ty: Type) ?u32 {
    if (v.type != ty) return null;
    if (c.expr_aliases.get(v)) |alias| return alias;
    const alias = (valueSpelling(c, v) orelse return null).declaration orelse return null;
    return if (c.table.typeAt(alias).alias.?.target == ty) alias else null;
}

pub fn valueType(c: *Checker, v: *const C.Expr) !TypeText {
    if (v.kind == .func) return signatureType(c, v.type, c.table.sigAt(v.kind.func.func).*);
    return .{ .resolved = try c.tn(v.type), .written = if (valueSpelling(c, v)) |w| w.text else null };
}

pub fn placeType(c: *Checker, local: u32, steps: []const C.Step, t: Type) !TypeText {
    if (!c.table.list.type_spellings.any()) return typeAt(c, t, c.src, null);
    if (steps.len == 0) return localType(c, t, c.locals.items[local]);
    const last = steps[steps.len - 1];
    if (last == .field or last == .variant_field) if (c.unnarrowed(steps, local, steps.len - 1).base().namedIndex()) |i| {
        const info = c.table.typeAt(i).*;
        const f = if (last == .field) info.fields[last.field] else info.variantRecord(last.variant_field.arm.index).fields[last.variant_field.index];
        return typeAt(c, t, info.src, f.start);
    };
    return typeAt(c, t, c.src, null);
}

fn partSpelling(c: *Checker, root: Type, path: []const C.Part) ?AliasSpelling {
    var parent = root;
    var site: ?TypeSite = null;
    for (path) |p| {
        const info = c.table.typeAt(parent.base().namedIndex() orelse break).*;
        const r = if (p.variant) |k| info.variantRecord(k) else info.record();
        const f = r.fields[p.field];
        site = .{ .src = info.src, .start = f.start };
        parent = f.type;
    }
    return if (site) |at| aliasSpelling(c, at.src, at.start) else null;
}

/// Whether a value of type `t` moves (see `Types.moves`).
pub fn moves(c: *Checker, t: Type) bool {
    return c.table.list.moves(t);
}

/// Whether a value of type `t` is a primitive (see `Types.primitive`).
pub fn primitive(c: *Checker, t: Type) bool {
    return c.table.list.primitive(t);
}

/// Whether a value of type `t` can be a view, a value that lies in another (see
/// `viewTypeIn`).
pub fn viewType(c: *const Checker, t: Type) bool {
    return viewTypeIn(c.table.list, t);
}

/// Whether `t` is a type parameter.
pub fn isParam(c: *Checker, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    return c.table.typeAt(i).param;
}

/// The type parameters this function body or field default may name.
pub fn typeScope(c: *Checker) []const Scoped {
    return if (c.sig) |s| s.scope else c.field_scope;
}

/// The type that `e` names when it is the name of one, as `Pair<u32, u8>` in
/// `Pair<u32, u8>.new()`: a struct, an enum, or a type parameter, with its type
/// arguments. Null when `e` names no type. `.err` after an error, which is reported.
pub fn typeNamed(c: *Checker, e: *const ast.Expr) !?Type {
    if (e.kind != .name) return null;
    const written = e.kind.name;
    if (c.findLocal(written) != null or !namesType(c, written)) return null;
    return try resolveType(c, .{ .text = written, .start = e.start });
}

/// Records that the body refers to the struct or enum `i`, by its name at `name`. Reports it if the
/// body can't see it.
fn useType(c: *Checker, i: u32, name: ast.Name, diagnostics: NameDiagnostics) !Type {
    try c.types.append(c.arena, i);
    const s = c.table.typeAt(i).*;
    if (s.in_test_file and !c.file.is_test_file) {
        if (diagnostics != .speculative) try testOnlyType(c.diags, c.src, name, s);
        return .err;
    }
    if (!seesType(c.src, s)) {
        if (diagnostics != .speculative) try privateType(c.diags, c.table.types(), c.src, name, s);
        return .err;
    }
    return Type.ofNamed(i);
}

/// The fix of an array's length `[text]` that names no constant: declare one, its name
/// spelled as a constant's (design/modules.md, Names, calls and modules), `COUNT` where `text` makes none, as `n`.
fn lengthFix(arena: Allocator, text: []const u8) ![]const u8 {
    if (ast.isConstantName(text)) return std.fmt.allocPrint(arena, "declare it, as `const {s}: usize = 4`, or write the length itself, as `[4]`", .{text});
    const spelled = try ast.toConstantName(arena, text);
    const name = if (ast.isConstantName(spelled)) spelled else "COUNT";
    return std.fmt.allocPrint(arena, "declare a constant, as `const {s}: usize = 4`, and write `[{s}]`; or write the length itself, as `[4]`", .{ name, name });
}
