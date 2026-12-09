//! Network habits: other languages' network and HTTP.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const FileHabit = @import("io.zig").FileHabit;
const isOneOf = @import("../helpers.zig").isOneOf;
const lastName = @import("../tables.zig").lastName;
const pastOwn = @import("../helpers.zig").pastOwn;
const stripParens = @import("../helpers.zig").stripParens;

/// The module the edits here name as `http::`.
const http = "std::http";

pub const call_rows = [_]habits.Row{
    // Go's `net.Dial("tcp", address)` and `net.Listen("tcp", address)`, and Rust's
    // `TcpStream::connect(address)` and `TcpListener::bind(address)`.
    .{ .module = "std::net", .handler = netCall },
    .{ .qualifiers = &.{ "TcpListener", "TCPListener", "Listener", "TcpStream", "TCPStream", "TcpConn", "TCPConn", "Conn", "Stream", "Socket", "TcpSocket" }, .handler = netCall },
    // Go's `http.HandleFunc(pattern, f)`, `http.ListenAndServe(address, nil)` and `http.Get(url)`.
    .{ .qualifiers = &.{"Query"}, .names = &.{"parse"}, .handler = queryParse },
    .{ .module = "std::http", .names = &.{"urlencode"}, .handler = urlencodeCall },
    .{ .qualifiers = &.{ "", "urllib.parse", "url" }, .names = &.{"urlencode"}, .handler = urlencodeCall },
    .{ .qualifiers = &.{ "", "io" }, .names = &.{"LimitReader"}, .handler = limitReaderCall },
    .{ .module = "std::http", .handler = httpCall },
    // `testing::fail_next(…)`: nothing makes a call fail on a simulated world.
    .{ .module = "std::testing", .handler = failNext },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = httpMethodHabit, .unless_field = false },
    .{ .handler = netMethodHabit },
};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{"http::Client.send_following_redirects"}, .handler = redirectCountHabit },
    .{ .functions = &.{"http::Routes<A>.add"}, .handler = routeAddHabit },
    .{ .functions = &.{"http::serve"}, .handler = serveRecordHabit },
    .{ .functions = &.{ "httptest::call", "httptest::call_and_leave" }, .handler = httptestRequestHabit },
    .{ .functions = &.{ "http::Headers.put", "http::Headers.add", "http::Response.bytes", "http::ClientRequest.bytes" }, .handler = checkHeaderLiteral },
};

fn netCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try netHabit(c, s.at, try s.what(c), NetHabit.ofType(lastName(s.qualifier)) orelse NetHabit.of(s.name));
    return true;
}

fn httpCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    if (habits.eqlLoose(s.name, "setcookie")) {
        const message = "an HTTP answer carries its own headers; `add_cookie` appends a Set-Cookie line";
        if (a.types.len == 2 and c.isStdType(a.types[0], "http::Response") and c.isStdType(a.types[1], "http::Cookie")) {
            try c.reportEdit(s.missingAt(), "unknown-function", message, s.edit(try c.print("{s}.headers->add_cookie({s})", .{ a.texts[0], a.texts[1] })));
        } else try c.report(s.missingAt(), "unknown-function", message, add_cookie_fix);
        return true;
    }
    try httpHabit(c, s.at, try s.what(c), s.name, a);
    return true;
}

fn queryParse(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.name_at, "unknown-function", try c.print("there is no `{s}`: a request's query is already decoded, and reading a form needs the request's media type and a body limit", .{try s.what(c)}), "read `req.query`, or, for a form body, write `let form = try req->read_form(limit, io)` before any read of `req.body`");
    return true;
}

const encode_pairs_fix = "for a query, build `http::Params` and write `request->set_query(params)`; for a form body write `http::ClientRequest.form(method, url, params)`; for one path segment write `http::percent_encode(text)`";

fn urlencodeCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.name_at, "unknown-function", try c.print("there is no `{s}`: a path segment, a query and a form are encoded where they are used", .{try s.what(c)}), encode_pairs_fix);
    return true;
}

fn limitReaderCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const body = a.texts.len == 2 and c.isStdType(a.types[0], "http::Body");
    try c.report(s.name_at, "unknown-function", try c.print("there is no `{s}`: an HTTP body's read takes its byte limit directly", .{try s.what(c)}), try c.print("for an HTTP body, write `try {s}->read_up_to({s}, io_request)` for a prefix, or `read_all(limit, io_request)` if a longer body should be an error", .{ if (body) a.texts[0] else "body", if (body) a.texts[1] else "n" }));
    return true;
}

fn failNext(c: *Checker, s: Shape) habits.Error!bool {
    if (!isFailureHabit(s.name)) return false;
    _ = try c.argsAlone(s.args);
    try peerHabit(c, s.missingAt(), try s.missing(c));
    return true;
}

/// Whether `name` would make the next calls fail on a simulated world, as
/// `testing::fail_next(…)` or `io->inject_error(…)`.
pub fn isFailureHabit(name: []const u8) bool {
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return false;
    const lower = std.ascii.lowerString(&buf, name);
    return std.mem.startsWith(u8, lower, "fail") or std.mem.indexOf(u8, lower, "inject") != null;
}

/// Whether `name` would script a server on a simulated world, as `io->serve(url, …)`.
pub fn isPeerHabit(name: []const u8) bool {
    return isOneOf(name, &.{ "serve", "mock", "stub", "route", "respond", "listen", "fake_server", "add_server" });
}

/// Another language's way to make a listener or a connection, by the last word of its name,
/// as Go's `net.Listen` and `net.Dial`, Rust's `TcpListener::bind` and `TcpStream::connect`:
/// `std::net`'s are functions on its types.
pub const NetHabit = enum {
    listen,
    connect,
    accept,

    pub fn of(name: []const u8) ?NetHabit {
        const words = [_]struct { []const u8, NetHabit }{
            .{ "listen", .listen },      .{ "listentcp", .listen },    .{ "bind", .listen },     .{ "tcplisten", .listen },
            .{ "connect", .connect },    .{ "dial", .connect },        .{ "dialtcp", .connect }, .{ "tcpconnect", .connect },
            .{ "connecttcp", .connect }, .{ "dialtimeout", .connect }, .{ "accept", .accept },
        };
        for (words) |w| if (habits.eqlLoose(name, w[0])) return w[1];
        return null;
    }

    /// The habit of a type of another language's, by its name, as `TcpStream`: a connection,
    /// or a listener; null for another name.
    pub fn ofType(name: []const u8) ?NetHabit {
        if (isOneOf(name, &.{ "TcpListener", "TCPListener", "Listener" })) return .listen;
        if (isOneOf(name, &.{ "TcpStream", "TCPStream", "TcpConn", "TCPConn", "Conn", "Stream", "Socket", "TcpSocket" })) return .connect;
        return null;
    }
};

/// Reports `what(…)`, at `at`, another language's way to make a listener or a connection,
/// of kind `kind`, or a function `std::net` lacks, null: each is a function on its type
/// (design/effects.md, Effects).
fn netHabit(c: *Checker, at: u32, what: []const u8, kind: ?NetHabit) !void {
    const import_net = try c.file.importIt(c.arena, c.file.modules.find("std::net").?);
    const io_fix = try c.ioFix();
    const address = "the address as one text, `\"host:port\"`, as `\"127.0.0.1:8080\"`";
    switch (kind orelse return c.report(at, "unknown-function", try c.print("there is no `{s}`: a listener and a connection are made by functions on their types, as a file is", .{what}), try c.print("write `net::Listener.open(address, io)` to listen, or `net::Connection.open(address, io)` to connect, each with {s}{s}{s}", .{ address, import_net, io_fix }))) {
        .listen => try c.report(at, "unknown-function", try c.print("there is no `{s}`: a listener is opened by a function on its type, as a file is, at an address written as one text", .{what}), try c.print("write `net::Listener.open(address, io)`, with {s}; port 0 lets the system pick one, which `listener.port()` gives{s}{s}", .{ address, import_net, io_fix })),
        .connect => try c.report(at, "unknown-function", try c.print("there is no `{s}`: a connection is opened by a function on its type, as a file is, at an address written as one text", .{what}), try c.print("write `net::Connection.open(address, io)`, with {s}; it fails with a `std::IoError`, as `Refused` where nothing listens{s}{s}", .{ address, import_net, io_fix })),
        .accept => try c.report(at, "unknown-function", try c.print("there is no `{s}`: the next connection is a function of the listener", .{what}), try c.print("write `listener->accept(io)`, on a `net::Listener` opened with `net::Listener.open(address, io)`{s}{s}", .{ import_net, io_fix })),
    }
}

/// The variant of `http::Method` that `name` is, a method's name in any case, as `GET`.
fn httpMethodOf(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Get", "Head", "Post", "Put", "Delete", "Patch", "Options" }) |v| if (std.ascii.eqlIgnoreCase(name, v)) return v;
    return null;
}

/// The fix where `e`, of `std::http`'s type `got`, stands where `want` is, in function
/// `func`: a client's response where the server's answer is, as fetch and Go share one
/// type; a response's body where its text is. Null for any other pair.
pub fn httpShapeFix(c: *Checker, want: Type, got: Type, e: *const ast.Expr, func: []const u8) !?[]const u8 {
    if (c.isStdType(want, "http::Response") and c.isStdType(got, "http::ClientResponse"))
        return try c.print("a response a client gets is an `http::ClientResponse`, which holds its connection, and an `http::Response` is the answer a server's handler returns: declare `{s}` to return `http::ClientResponse!std::IoError`", .{func});
    if (bodyForText(c, want, got))
        return try c.print("the body is still on the wire: read it whole, `return try {s}->read_all(1024 * 1024, io_request)`, through an `io` with a time limit", .{c.source(e)});
    return null;
}

/// Whether `got` is `std::http`'s `http::Body` where `want`, a `String`, is: the body
/// taken for its text, which a read with a limit gives.
pub fn bodyForText(c: *Checker, want: Type, got: Type) bool {
    return want == .string and c.isStdType(got, "http::Body");
}

/// A read of a request's whole body as text, `req.body->read_all(limit, io)`: the request's
/// name and the call's arguments, as written.
pub const BodyRead = struct { req: []const u8, args: []const u8 };

/// The read whose text is the one argument of `call`, as `json::deserialize<T>(own text)`:
/// written in place, or the value of the local it names. Null for text from anywhere else,
/// as a cookie's, which `read_json` doesn't replace.
pub fn bodyRead(c: *Checker, call: *const ast.Expr) ?BodyRead {
    const args = switch (stripParens(call).kind) {
        .path_call => |p| p.args,
        .call => |p| p.args,
        else => return null,
    };
    if (args.len != 1) return null;
    var x = stripParens(args[0]);
    if (x.kind == .name) {
        const l = c.findLocal(x.kind.name) orelse return null;
        const bound = c.locals.items[l].bound orelse return null;
        x = stripParens(bound.decl.value orelse return null);
    }
    if (x.kind == .@"try") x = stripParens(x.kind.@"try");
    const m = switch (x.kind) {
        .method_call => |m| m,
        else => return null,
    };
    if (!m.arrow or !std.mem.eql(u8, m.name.text, "read_all") or m.args.len != 2) return null;
    const f = switch (stripParens(m.object).kind) {
        .field => |f| f,
        else => return null,
    };
    if (!std.mem.eql(u8, f.name.text, "body")) return null;
    const req = requestNamed(c, f.object) orelse return null;
    return .{ .req = req, .args = c.src.text[m.args[0].start..m.args[1].end] };
}

/// The name of the `http::Request` local `e` is, as `req` in `req.body`.
pub fn requestNamed(c: *Checker, e: *const ast.Expr) ?[]const u8 {
    return localOf(c, e, "http::Request");
}

/// The name of the local `e` is, where its type is `std`'s `type_name`.
pub fn localOf(c: *Checker, e: *const ast.Expr, type_name: []const u8) ?[]const u8 {
    const x = stripParens(e);
    if (x.kind != .name) return null;
    const l = c.findLocal(x.kind.name) orelse return null;
    return if (c.isStdType(c.locals.items[l].type, type_name)) x.kind.name else null;
}

/// The fix for a request's body read as JSON by hand in a handler: `json::deserialize<T>(…)`,
/// `call`, given `req.body`, or the text of its read, whose arguments `read` holds.
/// `req->read_json<T>(limit, io)` refuses the body as `read_form` does, so `try` passes it up.
pub fn readJsonFix(c: *Checker, call: []const u8, req: []const u8, read: ?[]const u8) ![]const u8 {
    const paren = std.mem.indexOfScalar(u8, call, '(') orelse call.len;
    const lt = std.mem.indexOfScalar(u8, call[0..paren], '<');
    const types = if (lt) |i| call[i..paren] else "<T>";
    // Given `req.body` itself: a limit, and the handler's `io`, named so if it is `_`.
    var io: []const u8 = "io";
    var naming: []const u8 = "";
    if (read == null) if (c.sig) |sig| for (sig.params) |p| if (c.table.list.isIo(p.type)) {
        if (std.mem.eql(u8, p.name, "_")) naming = ", with the handler's `_: std::Io` renamed `io`" else io = p.name;
        break;
    };
    const args = read orelse try c.print("64 * 1024, {s}", .{io});
    return c.print("read it with `try {s}->read_json{s}({s})`{s}, in place of the body's read and `json::deserialize`: when `try` passes its error up, `std` answers a body that isn't `application/json` 415, one past the limit 413, and a document `{s}` can't read 400, with the fault and its path", .{ req, types, args, naming, if (types.len > 2) types[1 .. types.len - 1] else "T" });
}

/// Whether `ret`, a function's result, is a handler's, `http::Response!std::IoError`: an
/// error of another type is answered on a line of its own (design/http.md, The server), never put in a `std::IoError`'s place.
pub fn answersClient(c: *Checker, ret: Type) bool {
    return ret.isUnion() and c.isStdType(ret.unionValue(), "http::Response") and c.isStdType(ret.unionError(), "std::IoError");
}

/// How a handler answers an error of another type than `std::IoError`, after `if y.error
/// != null {`: a status, 400 shown (provisional); past a stream's `open`,
/// which sent the status, the stream cut short (design/http.md, The server).
pub fn handlerAnswer(c: *Checker) !struct { lead: []const u8, leave: []const u8 } {
    if (openStream(c)) |out| return .{
        .lead = try c.print("test the error and cut the answer short on a line of its own: `{s}` sent its status at `open`, and `discard` ends it, so the client sees a short answer, as in:", .{out}),
        .leave = try c.print("return (own {s}).discard()", .{out}),
    };
    return .{
        .lead = "test the error and answer the client on a line of its own, 400 where the request is at fault, `http::Response.empty(500)` where the server failed, as in:",
        .leave = "return http::Response.text(400, \"…\")",
    };
}

/// The local in scope that holds an `http::Stream` not yet ended: one opened here, past
/// which no other answer can be returned.
fn openStream(c: *Checker) ?[]const u8 {
    var i = c.locals.items.len;
    while (i > 0) {
        i -= 1;
        const l = c.locals.items[i];
        if (!l.hidden and !l.flow.gone and l.flow.moved == null and c.isStdType(l.type, "http::Stream")) return l.name;
    }
    return null;
}

/// The request of a call written as another client's `name(args)`, as `http.Get(url)`
/// or `client.post(url, body)`: `http::ClientRequest.new(http::Method.Get, url)`, or
/// `json` with the body where the call has one, `bytes` where that body is text.
fn requestFor(c: *Checker, name: []const u8, args: []const []const u8, types: []const Type) ![]const u8 {
    if (types.len > 0 and c.isStdType(types[0], "http::ClientRequest")) return args[0];
    const method = httpMethodOf(name) orelse "Get";
    const url = if (args.len > 0) args[0] else "url";
    const owned = if (std.mem.endsWith(u8, url, ")") or std.mem.startsWith(u8, url, "\"")) url else (try c.copyOf(url, .string)).?;
    if (args.len > 2 and httpMethodOf(name) != null and !std.mem.eql(u8, method, "Get")) {
        // `json` writes a value; text, JSON made elsewhere, goes as it is through `bytes`.
        if (types.len > 1 and types[1] == .string) return c.print("http::ClientRequest.bytes(http::Method.{s}, {s}, \"application/json\", {s})", .{ method, owned, args[1] });
        return c.print("http::ClientRequest.json(http::Method.{s}, {s}, {s})", .{ method, owned, args[1] });
    }
    return c.print("http::ClientRequest.new(http::Method.{s}, {s})", .{ method, owned });
}

/// Reports `object.name`, a field another client has where `std::http`'s has none: a
/// time limit on the client or the request, redirects followed by a switch, a status
/// read as a flag. Returns whether it did.
pub fn httpFieldHabit(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name) !bool {
    const info = c.table.types()[s];
    if (!info.src.in_std or info.field(name.text) != null) return false;
    const x = c.source(object);
    if (std.mem.eql(u8, info.name, "http::Request")) {
        if (std.mem.eql(u8, name.text, "path")) {
            try c.reportEdit(name.start, "request-escaped-path", "`http::Request.path` is now `escaped_path`: it keeps the path as sent, without the query; `parameter(name)` gives a decoded capture", .{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = "escaped_path" });
            return true;
        }
        if (std.mem.eql(u8, name.text, "args")) {
            try c.reportEdit(name.start, "unknown-field", "`http::Request` has no field `args`: its decoded query pairs are in `query`", .{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = "query" });
            return true;
        }
        if (std.mem.eql(u8, name.text, "URL")) {
            try c.report(name.start, "unknown-field", "`http::Request` has no `URL` field: it holds the decoded query and the escaped path separately", try c.print("write `{s}.query` for the decoded pairs (`.first(name)` or `.values(name)`), or `{s}.escaped_path` for the path as sent, without the query", .{ x, x }));
            return true;
        }
    }
    const client = std.mem.eql(u8, info.name, "http::Client");
    const request = std.mem.eql(u8, info.name, "http::ClientRequest");
    if ((client or request) and isOneOf(name.text, &.{ "timeout", "timeouts", "read_timeout", "connect_timeout", "deadline" })) {
        try c.report(name.start, "unknown-field", try c.print("`{s}` holds no time limit: a limit is the `io`'s, at the call, so the line that waits shows it, and a call can't widen a limit set before it", .{try c.named(info)}), "narrow the `io` of the call: `client.send(request, io.within(5s))`, or `let io_request = io.within(5s)` for the send and the body's read together");
        return true;
    }
    if ((client or request) and isOneOf(name.text, &.{ "follow_redirects", "max_redirects", "redirects", "allow_redirects", "redirect", "CheckRedirect" })) {
        try c.report(name.start, "unknown-field", try c.print("`{s}` has no `{s}`: `send` follows no redirect: a 3xx is a response, so no redirect is followed where a reader of the call can't see it", .{ try c.named(info), name.text }), redirect_fix);
        return true;
    }
    if (std.mem.eql(u8, info.name, "http::ClientResponse") and isOneOf(name.text, &.{ "ok", "is_success", "success", "status_code", "code", "text", "json", "content" })) {
        const status = isOneOf(name.text, &.{ "ok", "is_success", "success", "status_code", "code" });
        if (status)
            try c.report(name.start, "unknown-field", try c.print("`http::ClientResponse` has no field `{s}`: a status is data, `{s}.status`, and whether it is a failure is the program's to say, on a line a reviewer reads", .{ name.text, x }), try c.print("test it: `{s}.status == 200`, or `{s}.status < 400`", .{ x, x }))
        else if (std.mem.eql(u8, name.text, "json"))
            try c.report(name.start, "unknown-field", try c.print("`http::ClientResponse` has no field `json`: its body is still on the wire, the field `{s}.body`, an `http::Body`, read with a limit and through an `io`", .{x}), try c.print("write `try {s}->read_json<T>(1024 * 1024, io_request)`, which reads the body whole as one `T`, the type of the document", .{x}))
        else
            try c.report(name.start, "unknown-field", try c.print("`http::ClientResponse` has no field `{s}`: its body is still on the wire, the field `{s}.body`, an `http::Body`, read with a limit and through an `io`", .{ name.text, x }), try c.print("write `try {s}.body->read_all(1024 * 1024, io_request)`, which gives the body as a `String`", .{x}));
        return true;
    }
    return false;
}

/// The fix that builds a server as `std::http` does: a table of routes, then `serve`.
fn routesFix(c: *Checker) ![]const u8 {
    return c.print("make a table of routes, `var table = http::Routes<App>.new()`, add each with `table->add(http::Method.Get, \"/items/{{id}}\", get_item)`, its handler a declared function `fn get_item(req: http::Request, app: App, io: std::Io) http::Response!std::IoError`, and serve it with `http::serve(mut listener, table, app, http::Limits{{ .. }}, shutdown, http::report_faults_to_stderr, io)`{s}", .{try c.file.importIt(c.arena, c.file.modules.find("std::http").?)});
}

/// Reports `what(…)`, at `at`, a function `std::http` lacks, `name`, as Go's
/// `http.HandleFunc`, `http.ListenAndServe` or `http.Get` (design/http.md, The server).
fn httpHabit(c: *Checker, at: u32, what: []const u8, name: []const u8, args: anytype) !void {
    if (httpMethodOf(name) != null or isOneOf(name, &.{ "fetch", "request", "NewRequest", "Do", "Client", "send", "Send" })) {
        try c.report(at, "unknown-function", try c.print("there is no `{s}`: a request goes through a client, one value for the program that keeps its connections, and `client.send(request, io)` returns at the response's head", .{what}), try c.print("make the client once, `let client = http::Client.new(http::ClientConfig.standard())`, pass it where requests are sent, and write `var response = try client.send({s}, io.within(5s))`; then test `response.status` and read `response.body->read_all(limit, io)`", .{try requestFor(c, name, args.texts, args.types)}));
        return;
    }
    try c.report(at, "unknown-function", try c.print("there is no `{s}`: a server is a table of routes, an `http::Routes<A>` whose handlers are declared functions that return their answer, which `http::serve` runs", .{what}), try routesFix(c));
}

const add_cookie_fix = "write `answer.headers->add_cookie(http::Cookie{ name: \"id\", value: value, .. })` before returning the answer";

/// Reports Go's field names on an http::Cookie literal. It cannot guess a duration
/// or a SameSite variant from another library's value.
pub fn cookieField(c: *Checker, ty: Type, name: ast.Name) habits.Error!bool {
    if (!c.isStdType(ty, "http::Cookie")) return false;
    const fields = [_]struct { go: []const u8, kova: []const u8, example: ?[]const u8 = null }{
        .{ .go = "Name", .kova = "name" },
        .{ .go = "Value", .kova = "value" },
        .{ .go = "Path", .kova = "path" },
        .{ .go = "Domain", .kova = "domain" },
        .{ .go = "HttpOnly", .kova = "http_only" },
        .{ .go = "Secure", .kova = "secure" },
        .{ .go = "MaxAge", .kova = "max_age", .example = "write a duration, as in `max_age: 30s`, or omit it with `..` for a session cookie" },
        .{ .go = "SameSite", .kova = "same_site", .example = "write a variant, as in `same_site: http::SameSite.Strict`, or omit it with `..` for Lax" },
    };
    for (fields) |f| {
        if (!std.mem.eql(u8, name.text, f.go)) continue;
        const message = try c.print("`http::Cookie` has `{s}`, not `{s}`", .{ f.kova, f.go });
        if (f.example) |fix| {
            try c.report(name.start, "unknown-field", message, fix);
        } else try c.reportEdit(name.start, "unknown-field", message, .{ .start = name.start, .end = name.start + @as(u32, @intCast(name.text.len)), .text = f.kova });
        return true;
    }
    return false;
}

/// Reports `object.name(…)` on a type of `std::http`, `s`, which has no function `name`,
/// where another library has it: a route added by a function per method, as Express's
/// `app.get(…)`; a response made by its status, which is a field. Returns whether it did.
fn httpMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    const at = m.name.start;
    const s = m.s;
    const object = m.object;
    const name = m.name.text;
    const args = m.args;
    const on_type = m.on_type;
    const info = c.table.types()[s];
    if (!info.src.in_std) return false;
    const x = c.source(object);
    const headers = std.mem.eql(u8, info.name, "http::Headers");
    const answer = std.mem.eql(u8, info.name, "http::Response");
    if (!on_type and (headers or answer) and habits.eqlLoose(name, "setcookie")) {
        const a = try c.argsAlone(args);
        const message = "`add_cookie` appends one Set-Cookie line to the answer's headers";
        if (a.types.len == 1 and c.isStdType(a.types[0], "http::Cookie")) {
            try c.reportEdit(at, "unknown-function", message, m.edit(try c.print("{s}{s}->add_cookie({s})", .{ x, if (headers) "" else ".headers", a.texts[0] })));
        } else try c.report(at, "unknown-function", message, add_cookie_fix);
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::Request") and isOneOf(name, &.{ "Cookie", "get_cookie" })) {
        for (args) |arg| try c.argAlone(arg);
        const message = "read the first cookie with the given name with `cookie`";
        if (args.len == 1) {
            try c.reportEdit(at, "unknown-function", message, m.edit(try c.print("{s}.cookie({s})", .{ x, c.source(args[0]) })));
        } else try c.report(at, "unknown-function", message, "write `req.cookie(name)`");
        return true;
    }
    if (!on_type and std.mem.startsWith(u8, info.name, "http::Routes<")) {
        if (isOneOf(name, &.{ "after_each", "middleware", "use", "guard", "before_each" })) {
            for (args) |arg| try c.argAlone(arg);
            const message = try c.print("`{s}` has no `{s}`: recording an exchange is a server's job, and a route's handler checks who may do its work", .{ try c.named(info), name });
            const fix = if (std.mem.eql(u8, name, "after_each"))
                "pass a declared function `fn record(e: http::Exchange, app: App, io: std::Io)` to `http::serve`, before `io`; it sees responses with no matching route too"
            else
                "write the check at the start of the handler, and have the protected operation take the `User` the check gives it; pass an exchange recorder to `http::serve` if the job is reporting";
            try c.report(at, "unknown-function", message, fix);
            return true;
        }
        const method = httpMethodOf(name);
        if (method == null and !isOneOf(name, &.{ "handle", "handle_func", "HandleFunc", "Handle", "route", "any", "all", "on", "map" })) return false;
        const a = try c.argsAlone(args);
        // The pattern and the handler as written, where the call has both.
        const rest = if (a.texts.len == 2) try c.print("{s}, {s}", .{ a.texts[0], a.texts[1] }) else "pattern, handler";
        const message = try c.print("`{s}` has no function `{s}`: a route is added with `add`, the method an `http::Method`, the one `req.method` holds, so a wrong one doesn't compile", .{ try c.named(info), name });
        const code = try c.print("{s}->add(http::Method.{s}, {s})", .{ x, method orelse "Get", rest });
        const note = if (method == null) ", once for each method the route answers" else "";
        const fix: Checker.Fix = if (a.texts.len == 2) try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = code, .note = note, .import = http }) else .{ .text = try c.print("write `{s}`{s}", .{ code, note }) };
        try c.reportFix(at, "unknown-function", message, fix);
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::Client") and isOneOf(name, &.{ "follow_redirects", "allow_redirects", "CheckRedirect" })) {
        _ = try c.argsAlone(args);
        try c.report(at, "unknown-function", try c.print("`http::Client` has no function `{s}`: following redirects is a choice at the send, not a client setting", .{name}), redirect_fix);
        return true;
    }
    // Another client's call per method, `client.get(url)`, or `fetch`: one `send`.
    if (!on_type and std.mem.eql(u8, info.name, "http::Client") and (httpMethodOf(name) != null or isOneOf(name, &.{ "fetch", "request", "do", "Do", "execute", "call" }))) {
        const a = try c.argsAlone(args);
        try c.reportEdit(at, "unknown-function", try c.print("`http::Client` has no function `{s}`: every request is an `http::ClientRequest`, its method an `http::Method`, sent by `send`, which returns at the response's head", .{name}), .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}.send({s}, io.within(5s))", .{ x, try requestFor(c, name, a.texts, a.types) }), .io = true, .import = http });
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::ClientRequest") and std.mem.eql(u8, name, "query")) {
        const a = try c.argsAlone(args);
        const params = if (a.texts.len == 1 and c.isStdType(a.types[0], "http::Params")) a.texts[0] else "params";
        try c.report(at, "unknown-function", "`http::ClientRequest` has no function `query`: `set_query` replaces the query without changing a fragment", try c.print("on a `var` request, write `{s}->set_query({s})` with the pairs in `http::Params`", .{ x, params }));
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::Params") and isOneOf(name, &.{ "encode", "urlencode" })) {
        for (args) |a| try c.argAlone(a);
        try c.report(at, "unknown-function", try c.print("`http::Params` has no function `{s}`: the query or form is encoded by the request", .{name}), encode_pairs_fix);
        return true;
    }
    const body = std.mem.eql(u8, info.name, "http::Body");
    const response = std.mem.eql(u8, info.name, "http::ClientResponse");
    if (!on_type and (body or response) and (std.mem.eql(u8, name, "read_first") or (response and std.mem.eql(u8, name, "read_up_to")))) {
        const a = try c.argsAlone(args);
        const n = if (a.texts.len > 0) a.texts[0] else "n";
        const io = if (a.texts.len > 1) a.texts[1] else "io_request";
        try c.report(at, "unknown-function", try c.print("`{s}` has no function `{s}`: `http::Body.read_up_to` reads at most the requested number of bytes and leaves the rest unread", .{ info.name, name }), try c.print("write `try {s}{s}->read_up_to({s}, {s})` (a response body needs an `io` with a time limit)", .{ x, if (response) ".body" else "", n, io }));
        return true;
    }
    if (on_type and std.mem.eql(u8, info.name, "http::ClientRequest") and isOneOf(name, &.{ "empty", "get", "of" })) {
        const a = try c.argsAlone(args);
        const rest = if (a.texts.len == 2) try c.print("{s}, {s}", .{ a.texts[0], a.texts[1] }) else "method, url";
        const message = try c.print("`http::ClientRequest` has no function `{s}`: a request with no body is made by `new`, and one with a body by `text`, `json`, `bytes` or `form`", .{name});
        const code = try c.print("http::ClientRequest.new({s})", .{rest});
        var edit = m.edit(code);
        edit.import = http;
        try c.reportFix(at, "unknown-function", message, if (a.texts.len == 2) try c.fixOf(edit) else .{ .text = try c.print("write `{s}`", .{code}) });
        return true;
    }
    // The server's request on the client's side, as Go's `http.NewRequest`.
    if (on_type and std.mem.eql(u8, info.name, "http::Request") and isOneOf(name, &.{ "new", "get", "post", "empty", "text", "json" })) {
        const a = try c.argsAlone(args);
        const rest = if (a.texts.len == 2) try c.print("{s}, {s}", .{ a.texts[0], a.texts[1] }) else "http::Method.Get, url";
        const message = try c.print("`http::Request` has no function `{s}`: it is the request a server's handler is given, and only `std` makes one; a request a program sends is an `http::ClientRequest`", .{name});
        const note = ", or `text`, `json`, `bytes` or `form` for one with a body";
        const code = try c.print("http::ClientRequest.new({s})", .{rest});
        try c.reportFix(at, "unknown-function", message, if (a.texts.len == 2) try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = code, .note = note, .import = http }) else .{ .text = try c.print("write `{s}`{s}", .{ code, note }) });
        return true;
    }
    if (!on_type and headers) {
        if (isOneOf(name, &.{ "get", "Get" })) {
            for (args) |arg| try c.argAlone(arg);
            const message = try c.print("`http::Headers` has no function `{s}`: a name may have several lines; `first` reads the first, and `values` visits them all", .{name});
            if (args.len == 1) {
                try c.reportEdit(at, "unknown-function", message, m.edit(try c.print("{s}.first({s})", .{ x, c.source(args[0]) })));
            } else try c.report(at, "unknown-function", message, "write `headers.first(name)`");
            return true;
        }
        if (std.mem.eql(u8, name, "Set")) {
            for (args) |arg| try c.argAlone(arg);
            const message = "`http::Headers` has no function `Set`: `put` replaces every line of the name";
            if (args.len == 2) {
                try c.reportEdit(at, "unknown-function", message, m.edit(try c.print("{s}->put({s}, {s})", .{ x, c.source(args[0]), c.source(args[1]) })));
            } else try c.report(at, "unknown-function", message, "write `headers->put(name, value)`");
            return true;
        }
    }
    if (!on_type and isOneOf(info.name, &.{ "http::Request", "http::Response", "http::ClientRequest", "http::ClientResponse" }) and isOneOf(name, &.{ "Header", "headers" }) and args.len == 0) {
        try c.reportFix(at, "unknown-function", try c.print("`{s}` has no function `{s}`: its headers are a field, not a call", .{ info.name, name }), try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}.headers", .{x}), .note = "; to set a header on an answer, write `answer.headers->put(name, value)` before returning it" }));
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::Response") and std.mem.eql(u8, name, "with_header")) {
        for (args) |arg| try c.argAlone(arg);
        const key = if (args.len == 2) c.source(args[0]) else "name";
        const val = if (args.len == 2) c.source(args[1]) else "value";
        try c.report(at, "unknown-function", "`http::Response` has no function `with_header`: the answer carries its headers in its `headers` field", try c.print("bind the answer to a `var`, write `answer.headers->put({s}, {s})`, then return `answer`", .{ key, val }));
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::Request") and isOneOf(name, &.{ "header", "get_header", "headers" })) {
        const a = try c.argsAlone(args);
        const key = if (a.texts.len == 1) a.texts[0] else "name";
        const message = try c.print("`http::Request` has no function `{s}`: its headers are a field, `{s}.headers`, an `http::Headers`, as a response's are", .{ name, x });
        const note = ", which gives a view of the value, or null";
        const code = try c.print("{s}.headers.first({s})", .{ x, key });
        try c.reportFix(at, "unknown-function", message, if (a.texts.len == 1) try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = code, .note = note }) else .{ .text = try c.print("write `{s}`{s}", .{ code, note }) });
        return true;
    }
    if (!on_type and std.mem.eql(u8, info.name, "http::ClientStream") and std.mem.eql(u8, name, "refused")) {
        for (args) |arg| try c.argAlone(arg);
        try c.report(at, "unknown-function", "`http::ClientStream` has no function `refused`: `write` reports the peer's refusal itself", try c.print("bind `let sent = try {s}->write(bytes, io)`, stop producing the body when `sent == http::Upload.Refused`, and use `finish` to get the response", .{x}));
        return true;
    }
    // A response's body read as text by the response, as `requests`' `.text` or
    // `fetch`'s `.json()`; a status raised as an error.
    if (!on_type and std.mem.eql(u8, info.name, "http::ClientResponse")) {
        if (isOneOf(name, &.{ "text", "json", "bytes", "body", "content", "read", "read_all", "string" })) {
            for (args) |arg| try c.argAlone(arg);
            const message = try c.print("`http::ClientResponse` has no function `{s}`: its body is still on the wire, the field `{s}.body`, an `http::Body`, read with a limit and through an `io`", .{ name, x });
            if (std.mem.eql(u8, name, "json")) {
                // `response.json<Item>()` keeps its type; else `T`, the type to read.
                const after = c.src.text[m.name.start + name.len .. m.e.end];
                const types = if (std.mem.startsWith(u8, after, "<")) after[0 .. std.mem.indexOfScalar(u8, after, '(') orelse after.len] else "<T>";
                try c.report(at, "unknown-function", message, try c.print("write `try {s}->read_json{s}(1024 * 1024, io_request)`, which reads the body whole as one `{s}`: `std::IoError.TooLarge` past the limit, `BadResponse` for a document `{s}` can't read", .{ x, types, types[1 .. types.len - 1], types[1 .. types.len - 1] }));
                return true;
            }
            try c.report(at, "unknown-function", message, try c.print("write `try {s}.body->read_all(1024 * 1024, io_request)`, which gives the body as a `String`, or `std::IoError.TooLarge` past the limit", .{x}));
            return true;
        }
        if (isOneOf(name, &.{ "raise_for_status", "error_for_status", "ensure_success", "ok", "is_success", "success" })) {
            for (args) |arg| try c.argAlone(arg);
            try c.report(at, "unknown-function", try c.print("`http::ClientResponse` has no function `{s}`: a status is data, never an error, and whether it is a failure is the program's to say, on a line a reviewer reads", .{name}), try c.print("test the status: `if {s}.status != 200 {{ return … }}`, with an error of the program's own", .{x}));
            return true;
        }
    }
    if (on_type and std.mem.eql(u8, info.name, "http::Response") and std.mem.eql(u8, name, "status")) {
        const a = try c.argsAlone(args);
        const status = if (a.texts.len == 1) a.texts[0] else "status";
        const message = "`http::Response` has no function `status`: the status is a field of an answer, `answer.status`, and an answer is made with its status and its body";
        const note = try c.print(" for an answer with no body, or `http::Response.text({s}, text)`, `json({s}, text)` or `bytes({s}, type, bytes)`", .{ status, status, status });
        const code = try c.print("http::Response.empty({s})", .{status});
        try c.reportFix(at, "unknown-function", message, if (a.texts.len == 1) try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = code, .note = note, .import = http }) else .{ .text = try c.print("write `{s}`{s}", .{ code, note }) });
        return true;
    }
    return false;
}

/// Fixes six-argument `serve` calls by supplying the callback that writes faults to stderr.
fn serveRecordHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    if (call.args.len != 6 or call.e.kind != .path_call) return false;
    for (call.args) |arg| try c.argAlone(arg);
    const io = call.args[5];
    const line = if (std.mem.lastIndexOfScalar(u8, c.src.text[0..io.start], '\n')) |i| i + 1 else 0;
    const before = c.src.text[line..io.start];
    const sep = if (std.mem.trim(u8, before, " \t").len == 0) try c.print("\n{s}", .{before}) else " ";
    try c.reportEdit(io.start, "http-record", "`http::serve` takes a record function before `io`, called after each attempted exchange; where faults go is the program's choice", .{
        .start = io.start,
        .end = io.start,
        .text = try c.print("{s}::report_faults_to_stderr,{s}", .{ call.e.kind.path_call.module.text, sep }),
        .note = " to keep reporting server faults to standard error, or pass your own record function",
    });
    return true;
}

/// Migrates a path and body to one request, and diagnoses an explicitly HTTPS test URL.
fn httptestRequestHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    const args = call.args;
    const partial = std.mem.eql(u8, call.sig.short, "call_and_leave");
    const count: usize = if (partial) 5 else 4;
    const m = c.file.modules.find("std::http").?;
    if (args.len == count + 2) {
        const checked = try c.argsAlone(args);
        const bind = try c.file.fixModule(c.arena, m);
        const path = args[3].stripParens();
        const text = c.source(path);
        const url = if (std.mem.startsWith(u8, text, "\"/"))
            try c.print("\"http://httptest.test{s}", .{text[1..]})
        else
            try c.print("\"http://httptest.test${{{s}}}\"", .{text});
        const body = args[4].stripParens();
        const body_text = switch (body.kind) {
            .string, .interp, .give => c.source(body),
            else => (try c.copyOf(c.source(body), checked.types[4])) orelse return false,
        };
        const empty = body.kind == .string and body.kind.string.len == 0;
        const own = if (c.spawn.call == call.e) "own " else "";
        try c.reportEdit(args[2].start, "httptest-request", "`httptest` takes an `http::ClientRequest` instead of a method, path and body; its URL is not dialed", .{
            .start = args[2].start,
            .end = args[4].end,
            .text = if (empty)
                try c.print("{s}{s}::ClientRequest.new({s}, {s})", .{ own, bind.name, c.source(args[2]), url })
            else
                try c.print("{s}{s}::ClientRequest.text({s}, {s}, {s})", .{ own, bind.name, c.source(args[2]), url, body_text }),
            .import = bind.path,
        });
        return true;
    }
    if (args.len != count) return false;
    const request = pastOwn(args[2]).stripParens();
    const url = switch (request.kind) {
        .method_call => |r| url: {
            if (r.arrow or r.args.len < 2 or !isOneOf(r.name.text, &.{ "new", "text", "json", "bytes", "form" })) return false;
            if (!isClientRequest(c, m, c.source(r.object))) return false;
            break :url r.args[1].stripParens();
        },
        .struct_lit => |r| url: {
            if (!isClientRequest(c, m, r.type_name.text)) return false;
            for (r.fields) |field| if (std.mem.eql(u8, field.name.text, "url")) break :url field.value.stripParens();
            return false;
        },
        else => return false,
    };
    const scheme = switch (url.kind) {
        .string => |s| s,
        .interp => |pieces| if (pieces.len > 0 and pieces[0] == .bytes) pieces[0].bytes else return false,
        else => return false,
    };
    if (scheme.len < 8 or !std.ascii.eqlIgnoreCase(scheme[0..8], "https://")) return false;
    for (args) |arg| try c.argAlone(arg);
    try c.report(url.start, "httptest-https", "`httptest` serves the request locally, without TLS; its URL cannot start with `https://`", "use `http://`, as in `http://shop.test/items`; the URL's host is never dialed");
    return true;
}

fn isClientRequest(c: *Checker, module: u32, written: []const u8) bool {
    const sep = std.mem.lastIndexOf(u8, written, "::") orelse return false;
    return std.mem.eql(u8, written[sep + 2 ..], "ClientRequest") and c.file.lookup(written[0..sep]) == module;
}

/// Rejects literal bytes that cannot be sent in a header. Request-only names
/// are checked at send time: the same Headers can also hold an answer's lines.
fn checkHeaderLiteral(c: *Checker, call: habits.Args) habits.Error!bool {
    if (c.src.in_std) return false;
    const args = call.args;
    const bytes = std.mem.eql(u8, call.sig.short, "bytes");
    if (args.len != call.sig.params.len - @intFromBool(call.receiver != null)) return false;
    var reported = false;
    if (!bytes) {
        const name = args[0].stripParens();
        const problem: ?HeaderNameProblem = switch (name.kind) {
            .string => |text| headerNameProblem(text),
            .interp => |pieces| if (badHeaderPiece(pieces, headerTokenBytes)) not_header_token else null,
            else => null,
        };
        if (problem) |why| {
            try c.report(name.start, "http-header", why.message, why.fix);
            reported = true;
        }
    }
    const value = args[if (std.mem.eql(u8, call.sig.name, "http::ClientRequest.bytes")) 2 else 1].stripParens();
    const bad_value = switch (value.kind) {
        .string => |text| !headerValueBytes(text),
        .interp => |pieces| badHeaderPiece(pieces, headerValueBytes),
        else => false,
    };
    if (bad_value) {
        try c.report(value.start, "http-header", "a header value cannot hold a control byte other than a tab", if (bytes)
            "give just the media type, such as `\"image/png\"`, without a line break or other control byte"
        else
            "write just the value, without a line break or other control byte; put each header on its own line with `put` or `add`");
        reported = true;
    }
    if (reported) for (args) |arg| try c.argAlone(arg);
    return reported;
}

const HeaderNameProblem = struct { message: []const u8, fix: []const u8 };

const not_header_token: HeaderNameProblem = .{
    .message = "a header name must be a nonempty HTTP token",
    .fix = "write a name such as `\"content-type\"`, with no spaces or colons",
};

fn headerNameProblem(text: []const u8) ?HeaderNameProblem {
    if (text.len == 0 or !headerTokenBytes(text)) return not_header_token;
    if (std.ascii.eqlIgnoreCase(text, "set-cookie")) return .{
        .message = "`set-cookie` cannot be sent by `put` or `add`",
        .fix = add_cookie_fix,
    };
    for ([_][]const u8{ "content-length", "transfer-encoding", "connection" }) |framing| {
        if (std.ascii.eqlIgnoreCase(text, framing)) return .{
            .message = "`std` sends the framing headers itself",
            .fix = "remove this line; `std` frames the message from how it is sent",
        };
    }
    return null;
}

/// Go's writer idiom on a named HTTP answer: rewrite both calls in one edit.
pub fn httpHeaderChain(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    if (c.src.in_std) return false;
    const outer = e.kind.method_call;
    const inner = outer.object.stripParens();
    if (outer.arrow or !std.mem.eql(u8, outer.name.text, "Set") or outer.args.len != 2 or inner.kind != .method_call) return false;
    const header = inner.kind.method_call;
    if (header.arrow or !std.mem.eql(u8, header.name.text, "Header") or header.args.len != 0) return false;
    const object = header.object.stripParens();
    if (object.kind != .name) return false;
    const local = c.findLocal(object.kind.name) orelse return false;
    if (!c.isStdType(c.locals.items[local].type, "http::Response")) return false;
    try c.argAlone(header.object);
    for (outer.args) |arg| try c.argAlone(arg);
    try c.reportEdit(header.name.start, "unknown-function", "an HTTP answer carries its headers in a field, not in a writer's `Header()`", .of(e, try c.print("{s}.headers->put({s}, {s})", .{ c.source(header.object), c.source(outer.args[0]), c.source(outer.args[1]) })));
    return true;
}

/// Text outside `${…}` is written as-is, regardless of what is inside.
fn badHeaderPiece(pieces: []const ast.Piece, comptime valid: fn ([]const u8) bool) bool {
    for (pieces) |piece| if (piece == .bytes and !valid(piece.bytes)) return true;
    return false;
}

/// RFC 9110's token bytes, as in std/http's `token`.
fn headerTokenBytes(text: []const u8) bool {
    for (text) |b| {
        if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return false;
    }
    return true;
}

/// RFC 9110's field-value bytes, as in std/http's `plain`.
fn headerValueBytes(text: []const u8) bool {
    for (text) |b| if ((b < 32 and b != '\t') or b == 127) return false;
    return true;
}

const redirect_fix = "write `client.send_following_redirects(request, io.within(5s))` to follow up to 10 redirects; to approve each hop yourself, use `send` and read `response.headers.first(\"location\")`";

fn redirectCountHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    if (c.src.in_std or call.e.kind != .method_call or call.args.len != 3) return false;
    _ = try c.argsAlone(call.args);
    try c.report(call.e.start, "argument-count", "`send_following_redirects` takes the request and the `io`, with no hop count at the call: it follows at most 10 redirects", redirect_fix);
    return true;
}

/// Reports `table->add(…)` on an `http::Routes`, whose pattern, a literal, names the method,
/// as Go 1.22's `"GET /items"`, or is no path. Returns whether it did.
fn routeAddHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    const e = call.e;
    const args = call.args;
    if (c.src.in_std or e.kind != .method_call) return false;
    const at = @as(usize, @intFromBool(args.len == 3));
    if (args.len < 2 or args.len > 3 or args[at].kind != .string) return false;
    const written = args[at].kind.string;
    const x = c.source(e.kind.method_call.object);
    const handler = c.source(args[args.len - 1]);
    const space = std.mem.indexOfScalar(u8, written, ' ');
    const method = if (space) |i| httpMethodOf(written[0..i]) else null;
    if (method != null or args.len == 2) {
        const path = if (method != null) std.mem.trimStart(u8, written[space.? + 1 ..], " ") else written;
        for (args) |a| try c.argAlone(a);
        try c.reportEdit(args[at].start, "route-pattern", try c.print("`\"{s}\"` names the method inside the pattern, where a misspelled one, as `\"GTE /items\"`, would compile: the method is the first argument, an `http::Method`, so a wrong one doesn't", .{written}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}->add(http::Method.{s}, \"{s}\", {s})", .{ x, method orelse "Get", path, handler }), .import = http });
        return true;
    }
    if (written.len == 0 or written[0] != '/') {
        for (args) |a| try c.argAlone(a);
        try c.reportEdit(args[at].start, "route-pattern", try c.print("`\"{s}\"` is no pattern: a pattern is a path, which starts with `/`", .{written}), .of(args[at], try c.print("\"/{s}\"", .{written})));
        return true;
    }
    return false;
}

/// Reports a call, at `at`, that would script a failure or a server on the world, as
/// `testing::fail_next(…)` or `io->serve(url, …)`, `message` naming what has no such
/// function: nothing makes a call fail on a simulated world, and a failure on the network
/// comes from the test's own peer.
pub fn peerHabit(c: *Checker, at: u32, message: []const u8) !void {
    try c.report(at, "unknown-function", try c.print("{s}: nothing makes a call fail or answer on a simulated world; a server the code under test talks to, and its failures, come from the test's own peer, as Go's `httptest.Server` is a real server the test starts", .{message}), try c.print("run the peer as a task beside the code under test: it listens at the address the code opens, `var peer = try net::Listener.open(\"example.com:80\", io)`, accepts with `peer->accept(io)`, and answers, closes the connection, or stalls with `time::sleep(d, io)`, as the test needs{s}", .{try c.file.importIt(c.arena, c.file.modules.find("std::net").?)}));
}

/// Reports `object.name(…)` on a type of `std::net`, `s`, which has no function `name`, when
/// it reads on the half that writes, writes on the half that reads, or closes. Returns
/// whether it did.
fn netMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const at = m.name.start;
    const s = m.s;
    const object = m.object;
    const name = m.name.text;
    const info = c.table.types()[s];
    if (!info.src.in_std or !std.mem.startsWith(u8, info.name, "net::")) return false;
    const x = c.source(object);
    const kind = FileHabit.of(name) orelse if (isOneOf(name, &.{ "read_line", "shutdown" })) (if (std.mem.eql(u8, name, "shutdown")) FileHabit.close else FileHabit.read) else return false;
    // The other half of the same split, by its field when `x` names one so.
    const halves = if (std.mem.endsWith(u8, x, ".writer")) x[0 .. x.len - ".writer".len] else if (std.mem.endsWith(u8, x, ".reader")) x[0 .. x.len - ".reader".len] else "halves";
    if (std.mem.eql(u8, info.name, "net::WriteHalf") and kind == .read) {
        try c.report(at, "unknown-function", try c.print("`net::WriteHalf` has no function `{s}`: it is the half of a connection that writes, and the half that reads is a `net::ReadHalf`, the split's `reader`", .{name}), try c.print("read through the other half: `var input = {s}.reader`, then `input->read(mut buf, io)`, or a `std::BufferedReader<net::ReadHalf>` over it for lines", .{halves}));
    } else if (std.mem.eql(u8, info.name, "net::ReadHalf") and kind == .write) {
        try c.report(at, "unknown-function", try c.print("`net::ReadHalf` has no function `{s}`: it is the half of a connection that reads, and the half that writes is a `net::WriteHalf`, the split's `writer`", .{name}), try c.print("write through the other half: `var output = {s}.writer`, then `output->write(bytes, io)`", .{halves}));
    } else if (kind == .close) {
        const listener = std.mem.eql(u8, info.name, "net::Listener");
        try c.report(at, "close", try c.print("there is no `{s}.{s}`: {s} closes when its owner goes out of scope, as memory is freed, and closing can't fail", .{ try c.named(info), name, if (listener) "a listener" else "a connection" }), try c.print("remove the call, and let `{s}` go out of scope{s}", .{ x, if (listener) "" else "; dropping the half that writes ends what the connection sends, and the peer reads null" }));
    } else return false;
    return true;
}
