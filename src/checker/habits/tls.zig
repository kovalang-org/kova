//! TLS habits: Go's `crypto/tls`, Rust's rustls, native-tls and openssl, Python's `ssl`.
//! `std::tls` has two types: a connection, made over a `net::Connection` by
//! `tls::Connection.client(conn, name, roots, io)`, and the roots it trusts, `tls::Roots`;
//! no config, no connector, and every failure a `std::IoError` (design/security.md, TLS).

const std = @import("std");
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const lastName = @import("../tables.zig").lastName;

pub const call_rows = [_]habits.Row{
    // Go's `tls.Dial("tcp", address, config)` and `tls.Client(conn, config)`, and any other
    // function `std::tls` lacks, as `tls::connect(…)`.
    .{ .module = "std::tls", .handler = tlsCall },
    // Go's `x509.SystemCertPool()` and `x509.NewCertPool()`: the roots are `tls::Roots`.
    .{ .module = "std::x509", .names = &.{ "systemcertpool", "newcertpool", "certpool", "systemroots", "rootcerts" }, .loose = true, .handler = rootsCall },
    // Rust's `rustls::ClientConnection::new(…)`, `native_tls::TlsConnector::new()` and
    // `openssl::ssl::SslConnector::builder(…)`, Python's `ssl.create_default_context()`.
    .{ .qualifiers = &.{ "rustls", "native_tls", "openssl", "ssl", "tokio_rustls", "tokio_native_tls", "TlsConnector", "SslConnector", "ClientConnection", "StreamOwned", "TlsStream", "SslStream", "ClientConfig", "RootCertStore", "SslContext" }, .handler = tlsCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = tlsMethodHabit },
};

/// What another language's TLS name stands for here, by its last name.
pub const TlsHabit = enum {
    /// A connection, or what makes one: Go's `tls.Conn`, Rust's `TlsStream`, a connector.
    connection,
    /// A client's settings: Go's `tls.Config`, rustls's `ClientConfig`.
    config,
    /// The certificates trusted: Go's `x509.CertPool`, rustls's `RootCertStore`.
    roots,
    /// An error type of TLS's own.
    err,

    /// The habit of a type named `name`, as written after `tls::`, `rustls::` or another
    /// TLS library's module; null for a name none has.
    pub fn ofType(name: []const u8) ?TlsHabit {
        if (std.mem.endsWith(u8, name, "Error")) return .err;
        if (isOneOf(name, &.{ "Config", "ClientConfig", "TlsConfig", "Context", "SslContext", "ConfigBuilder", "ClientConfigBuilder" })) return .config;
        if (isOneOf(name, &.{ "CertPool", "RootCertStore", "CertStore", "TrustStore", "TrustAnchors", "RootStore", "Certificates" })) return .roots;
        if (isOneOf(name, &.{ "Conn", "Connection", "Stream", "TlsStream", "SslStream", "Client", "ClientConnection", "Connector", "TlsConnector", "SslConnector", "StreamOwned", "Session", "Socket", "TlsSocket", "SslSocket", "TlsConnection" })) return .connection;
        return null;
    }

    /// The habit of a type named `name` with no module: the names no program's own type
    /// would take, as `TlsStream`.
    pub fn ofBare(name: []const u8) ?TlsHabit {
        if (isOneOf(name, &.{ "TlsStream", "SslStream", "TlsConnector", "SslConnector", "TlsConnection", "TlsSocket", "SslSocket" })) return .connection;
        if (isOneOf(name, &.{ "TlsConfig", "SslContext" })) return .config;
        if (isOneOf(name, &.{ "RootCertStore", "CertPool" })) return .roots;
        if (isOneOf(name, &.{ "TlsError", "SslError" })) return .err;
        return null;
    }

    /// The error's message, of a type named `what` as written.
    pub fn message(h: TlsHabit, arena: std.mem.Allocator, what: []const u8) ![]const u8 {
        return switch (h) {
            .connection => std.fmt.allocPrint(arena, "there is no `{s}`: a TLS connection is a `tls::Connection`, a `std::Reader` and a `std::Writer`, made over a TCP connection already open", .{what}),
            .config => std.fmt.allocPrint(arena, "there is no `{s}`: a TLS client has no settings but the roots it trusts, which `tls::Connection.client` takes", .{what}),
            .roots => std.fmt.allocPrint(arena, "there is no `{s}`: the certificates a client trusts are a `tls::Roots`", .{what}),
            .err => std.fmt.allocPrint(arena, "there is no `{s}`: every failure of TLS is a `std::IoError`, as the network's are", .{what}),
        };
    }

    /// The error's fix.
    pub fn fix(h: TlsHabit) []const u8 {
        return switch (h) {
            .connection => "write `tls::Connection`, made with `tls::Connection.client(conn, name, roots, io)` over a `net::Connection`",
            .config => "pass the roots, a `tls::Roots`, to `tls::Connection.client(conn, name, roots, io)`",
            .roots => roots_fix,
            .err => "write `std::IoError`, whose kinds for TLS are `CertificateUntrusted`, `CertificateExpired`, `CertificateWrongName`, `TlsFailed` and `TlsNeedsAesGcm`",
        };
    }
};

const roots_fix = "write `tls::Roots`, made with `tls::Roots.system(io)` for the system's roots, or `tls::Roots.parse_pem(text)` for a program's own, which `roots->add_pem(text)` adds beside the system's";

/// The imports of `std::tls` and `std::net` the file lacks, as a fix's end: `, with `import
/// std::tls` at the top of the file`, or empty.
fn importsFix(c: *Checker, net: bool) ![]const u8 {
    const paths = [_][]const u8{ "std::tls", "std::net" };
    var missing: [2][]const u8 = undefined;
    var n: usize = 0;
    for (paths[0..if (net) 2 else 1]) |path| if (!c.file.imported(c.file.modules.find(path).?)) {
        missing[n] = path;
        n += 1;
    };
    return switch (n) {
        0 => "",
        1 => c.print(", with `import {s}` at the top of the file", .{missing[0]}),
        else => c.print(", with `import {s}` and `import {s}` at the top of the file", .{ missing[0], missing[1] }),
    };
}

/// The fix that makes a TLS connection, with the imports and the `io` the body lacks.
fn clientFix(c: *Checker) ![]const u8 {
    return c.print("open the TCP connection, `let conn = try net::Connection.open(address, io)`, then write `var secure = try tls::Connection.client(conn, name, roots, io)`, `name` the server's host name and `roots` from `tls::Roots.system(io)`{s}{s}", .{ try importsFix(c, true), try c.ioFix() });
}

/// The fix that makes the roots, in place of a call.
fn rootsCallFix(c: *Checker) ![]const u8 {
    return c.print("write `tls::Roots.system(io)` for the system's roots, or `tls::Roots.parse_pem(text)` for a program's own; `roots->add_pem(text)` adds one beside the system's{s}", .{try importsFix(c, false)});
}

fn tlsCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    const what = try s.what(c);
    const kind = TlsHabit.ofType(lastName(s.qualifier));
    if (kind == .roots) {
        try c.report(s.at, "unknown-function", try c.print("there is no `{s}`: the certificates a client trusts are a `tls::Roots`", .{what}), try rootsCallFix(c));
        return true;
    }
    try c.report(s.at, "unknown-function", try c.print("there is no `{s}`: a TLS connection is made over a TCP connection already open, by a function on its type, with the server's name and the roots it trusts", .{what}), try clientFix(c));
    return true;
}

fn rootsCall(c: *Checker, s: Shape) habits.Error!bool {
    _ = try c.argsAlone(s.args);
    try c.report(s.at, "unknown-function", try c.print("there is no `{s}`: the certificates a client trusts are a `tls::Roots`", .{try s.what(c)}), try rootsCallFix(c));
    return true;
}

/// Reports `object.name(…)` on a type of `std::tls`, which has no function `name`: a
/// connection made another way than `client`, closed or split as another library's is, roots
/// made or added to as Go's `CertPool`. Returns whether it did.
fn tlsMethodHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.types()[m.s];
    if (!info.src.in_std) return false;
    const name = m.name.text;
    const at = m.name.start;
    if (std.mem.eql(u8, info.name, "tls::Connection")) {
        if (m.on_type) {
            _ = try c.argsAlone(m.args);
            try c.report(at, "unknown-function", try c.print("`tls::Connection` has no function `{s}`: a client's connection is made by `client`, over a TCP connection already open", .{name}), try clientFix(c));
            return true;
        }
        const x = c.source(m.object);
        if (isOneOf(name, &.{ "shutdown", "close_notify", "send_close_notify", "close_write", "Close", "disconnect", "end" })) {
            _ = try c.argsAlone(m.args);
            try c.report(at, "unknown-function", try c.print("`tls::Connection` has no function `{s}`: `close(io)` ends it, sending close_notify, which tells the peer that what was written is whole", .{name}), try c.print("write `try {s}.close(io)`", .{x}));
            return true;
        }
        if (isOneOf(name, &.{ "split", "try_clone", "clone", "into_split" })) {
            _ = try c.argsAlone(m.args);
            try c.report(at, "unknown-function", try c.print("`tls::Connection` has no function `{s}`: one task reads and writes it, as what it reads may owe the peer a reply", .{name}), try c.print("read and write `{s}` from the one task that holds it", .{x}));
            return true;
        }
        return false;
    }
    if (std.mem.eql(u8, info.name, "tls::Roots")) {
        _ = try c.argsAlone(m.args);
        if (m.on_type) {
            try c.report(at, "unknown-function", try c.print("`tls::Roots` has no function `{s}`: roots are the system's, or a program's own from PEM", .{name}), try rootsCallFix(c));
            return true;
        }
        if (!isOneOf(name, &.{ "add", "add_cert", "add_certificate", "append", "append_certs_from_pem", "AppendCertsFromPEM", "AddCert", "add_parsable_certificates", "add_pem_file", "load_verify_locations" })) return false;
        const text = if (m.args.len == 1) c.source(m.args[0]) else "text";
        try c.report(at, "unknown-function", try c.print("`tls::Roots` has no function `{s}`: a program's own root is added as PEM text, which fails with an `x509::ParseError` where it doesn't parse", .{name}), try c.print("write `{s}->add_pem({s})`, and test or `try` its result", .{ c.source(m.object), text }));
        return true;
    }
    return false;
}
