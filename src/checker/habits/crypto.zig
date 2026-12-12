//! Crypto habits (design/security.md, Cryptography): a hash of bytes named where it
//! is written, as `crypto::HashAlgorithm.Sha256.digest(b)`, which is `crypto::sha256(b)`; a
//! keyed job called on its algorithm, as `alg.hmac(key, m)`, which is the key's,
//! `key.hmac(alg, m)`; an HMAC tag compared with `==`, which is `key.verify_hmac(alg, m,
//! tag)`; another language's constant-time comparison, as Go's
//! `subtle.ConstantTimeCompare(a, b)`, which is `crypto::constant_time_equal(a, b)`; another
//! language's hash of bytes, as Python's `hashlib.md5(b)`, Go's `sha1.Sum(b)` or a
//! `checksum::sha1(b)`, which is `crypto::md5(b)`, `crypto::sha1(b)`; `HashAlgorithm.Md5`,
//! an unsupported variant (`variantHabit`); and unsupported type names `crypto::Hash` and
//! `crypto::Aead` (`renamedType`). A signature checked by a function of its parts, as
//! `crypto::verify_ecdsa_p256(point, hash, m, sig)` or Go's
//! `ecdsa.VerifyASN1(pub, hash, sig)`, which is the key's, `key.verify(alg, m, sig)`; another
//! name of a signature's algorithm, as ring's `ECDSA_P256_SHA256_FIXED`, JOSE's `ES256` or an
//! ECDSA one with no form (`signatureVariant`, `signatureConstant`); and `x509::PublicKey`,
//! which should be `crypto::PublicKey` (`movedType`). Foreign password hash calls get prose fixes.

const std = @import("std");
const diag = @import("../../diag.zig");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const lastName = @import("../tables.zig").lastName;
const ImportRow = @import("types.zig").ImportRow;

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"md5"}, .match = .bare_or_std, .fix = .{ .advice = "write `import std::crypto` and call `crypto::md5(bytes)` for a format that requires MD5; use `crypto::sha256(bytes)` for a new cryptographic digest" } },
    .{ .names = &.{ "hashlib", "hasher", "digest", "sha1", "sha2", "sha256", "sha512" }, .match = .bare_or_std, .fix = .{ .advice = "write `import std::crypto`: `crypto::sha256(bytes) [32]u8`, `crypto::sha384` and `crypto::sha512` hash bytes, and `crypto::sha1` and `crypto::md5` for a format that names them" } },
};

const hash_algorithm = "crypto::HashAlgorithm";

/// Replacement name and explanation for an unsupported `std::crypto` type name.
pub fn renamedType(last: []const u8) ?struct { name: []const u8, why: []const u8 } {
    if (std.mem.eql(u8, last, "Hash")) return .{ .name = "HashAlgorithm", .why = "the hash of a keyed or negotiated job, as an HMAC's or a TLS suite's, is a `crypto::HashAlgorithm`, and `std::Hash` a map key's" };
    if (std.mem.eql(u8, last, "Aead")) return .{ .name = "AeadAlgorithm", .why = "an authenticated cipher chosen where it runs, as a TLS suite's, is a `crypto::AeadAlgorithm`, as such a hash is a `crypto::HashAlgorithm`" };
    return null;
}

/// Replacement name and explanation for a key or signature type looked up in `std::x509`.
pub fn movedType(last: []const u8) ?struct { name: []const u8, why: []const u8 } {
    if (std.mem.eql(u8, last, "PublicKey")) return .{ .name = "PublicKey", .why = "a key that checks signatures is a `crypto::PublicKey`, made by `crypto::PublicKey.rsa`, `p256` or `p384`, and a certificate's `public_key` a `?crypto::PublicKey`, null for a key `std::crypto` doesn't verify with" };
    if (std.mem.eql(u8, last, "SignatureAlgorithm")) return .{ .name = "SignatureAlgorithm", .why = "a signature's algorithm is a `crypto::SignatureAlgorithm`, which `key.verify(alg, message, signature)` takes, and a certificate's `signature_algorithm` a `?crypto::SignatureAlgorithm`, null for one `std::crypto` doesn't verify" };
    return null;
}

pub const call_rows = [_]habits.Row{
    // `crypto::equal(a, b)`, its name before `constant_time_equal`; Go's
    // `subtle.ConstantTimeCompare(a, b)` and `hmac.Equal(a, b)`, Python's
    // `hmac.compare_digest(a, b)`, Node's `crypto.timingSafeEqual(a, b)`, Rust's
    // `constant_time_eq(a, b)`.
    .{ .module = "std::crypto", .names = &.{ "equal", "equals", "compare", "constanttimecompare", "constanttimeeq", "constanttimeequals", "comparedigest", "timingsafeequal", "securecompare", "ct_eq" }, .loose = true, .handler = constantTimeCall },
    .{ .qualifiers = &.{ "subtle", "hmac" }, .names = &.{ "constanttimecompare", "equal", "comparedigest" }, .loose = true, .handler = constantTimeCall },
    .{ .qualifiers = &.{""}, .names = &.{ "constanttimeeq", "constanttimecompare", "timingsafeequal", "comparedigest" }, .loose = true, .handler = constantTimeCall },
    .{ .qualifiers = &.{ "sha256", "sha512", "sha1", "md5" }, .names = &.{ "New", "New384" }, .handler = streamConstructor },
    .{ .qualifiers = &.{ "Sha256", "Sha384", "Sha512", "Sha1", "Md5" }, .names = &.{ "new", "init" }, .on_types = true, .handler = streamConstructor },
    .{ .qualifiers = &.{"hashlib"}, .names = &.{ "sha256", "sha384", "sha512", "sha1", "md5" }, .handler = streamConstructor },
    .{ .module = "std::crypto", .names = &.{"createHash"}, .handler = streamConstructor },
    .{ .qualifiers = &.{""}, .names = &.{ "createHash", "SHA256_Init", "EVP_DigestInit", "EVP_DigestInit_ex" }, .handler = streamConstructor },
    .{ .qualifiers = &.{""}, .names = &.{ "SHA256_Update", "SHA256_Final" }, .handler = opensslStreamCall },
    // Python's `hashlib.md5(b)`, a checksum module's `checksum::sha1(b)`; Go's `md5.Sum(b)`,
    // `sha1.Sum(b)`, `sha256.Sum256(b)`, `sha512.Sum384(b)`.
    .{ .module = "std::checksum", .names = &.{ "md5", "sha1", "sha256", "sha384", "sha512" }, .handler = namedHashCall },
    .{ .qualifiers = &.{"hashlib"}, .names = &.{ "md5", "sha1", "sha256", "sha384", "sha512" }, .handler = namedHashCall },
    .{ .qualifiers = &.{ "md5", "sha1", "sha256", "sha512" }, .names = &.{ "Sum", "Sum256", "Sum384", "Sum512" }, .handler = namedHashCall },
    // The functions of a key's parts before `key.verify`.
    .{ .module = "std::crypto", .names = &.{ "verify_ecdsa_p256", "verify_ecdsa_p384", "verify_rsa_pkcs1", "verify_rsa_pss" }, .handler = partsVerifyCall },
    // Go's `ecdsa.VerifyASN1(pub, hash, sig)`, `ecdsa.Verify(pub, hash, r, s)`,
    // `rsa.VerifyPKCS1v15(pub, hash, hashed, sig)`, `rsa.VerifyPSS(pub, hash, digest, sig,
    // opts)`; Node's `crypto.verify(alg, data, key, sig)`.
    .{ .qualifiers = &.{ "ecdsa", "rsa" }, .names = &.{ "verifyasn1", "verify", "verifypkcs1v15", "verifypss" }, .loose = true, .handler = goVerifyCall },
    .{ .module = "std::crypto", .names = &.{ "verify", "verify_signature", "verifysignature" }, .loose = true, .handler = goVerifyCall },
    .{ .qualifiers = &.{"bcrypt"}, .names = &.{ "GenerateFromPassword", "hashpw", "hash", "CompareHashAndPassword", "checkpw", "compare" }, .handler = passwordCall },
    .{ .qualifiers = &.{"argon2"}, .names = &.{ "hash", "verify", "needsRehash", "PasswordHasher", "IDKey" }, .handler = passwordCall },
    .{ .qualifiers = &.{ "pbkdf2", "scrypt" }, .names = &.{"Key"}, .handler = passwordCall },
    .{ .qualifiers = &.{"hashlib"}, .names = &.{ "pbkdf2_hmac", "scrypt" }, .handler = passwordCall },
    .{ .module = "std::crypto", .names = &.{"pbkdf2"}, .handler = passwordCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = keyedOnAlgorithm },
    .{ .handler = streamMethod },
};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{"crypto::HashAlgorithm.digest"}, .handler = literalDigest },
};

/// Password records aren't raw key bytes or bcrypt. Don't guess how to edit the call.
fn passwordCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    const q = lastName(s.qualifier);
    const hash = "try crypto::hash_password(pw, io)";
    const verify = "try crypto::verify_password(pw, stored)";
    const steps = if (std.mem.eql(u8, q, "bcrypt"))
        if (isOneOf(s.name, &.{ "CompareHashAndPassword", "checkpw", "compare" }))
            "check new PHC records with `" ++ verify ++ "`; existing bcrypt records need a separate migration verifier"
        else
            "write new PHC records with `" ++ hash ++ "`, without a salt or rounds argument; existing bcrypt records need a separate migration verifier"
    else if (std.mem.eql(u8, q, "argon2") and !std.mem.eql(u8, s.name, "IDKey"))
        "write with `" ++ hash ++ "`, check with `" ++ verify ++ "` (password first, error on refusal), and check for an upgrade, not just different parameters, with `try crypto::password_needs_rehash(stored)`"
    else
        "for password storage, write with `" ++ hash ++ "`; for raw key bytes in an existing protocol, std has no equivalent here";
    for (s.args) |a| try c.argAlone(a);
    const m = c.file.modules.find("std::crypto").?;
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), try c.print("{s}{s}", .{ steps, if (c.file.imported(m)) "" else "; add `import std::crypto`" }));
    return true;
}

/// Another language's constant-time comparison, `s`: `crypto::constant_time_equal(a, b)`.
fn constantTimeCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    const message = try c.print("{s}: two secrets are compared in a time that depends on their lengths alone by `crypto::constant_time_equal(a, b)`; an HMAC tag received is checked by its key, `key.verify_hmac(alg, message, tag)`", .{try s.missing(c)});
    if (s.args.len != 2) {
        try c.report(s.missingAt(), "unknown-function", message, "write `crypto::constant_time_equal(a, b)`, with `import std::crypto` at the top of the file if it isn't");
        return true;
    }
    const text = try c.print("crypto::constant_time_equal({s}, {s})", .{ c.source(s.args[0]), c.source(s.args[1]) });
    try c.reportEdit(s.missingAt(), "unknown-function", message, .{ .start = s.e.start, .end = s.e.end, .text = text, .import = "std::crypto" });
    return true;
}

/// A hash of bytes `std::crypto` names, as `md5`: its name in prose, its digest's size, and
/// whether it is broken against collisions.
const named_hashes = [_]struct { name: []const u8, stream: []const u8, prose: []const u8, size: []const u8, broken: bool = false }{
    .{ .name = "md5", .stream = "Md5", .prose = "MD5", .size = "16", .broken = true },
    .{ .name = "sha1", .stream = "Sha1", .prose = "SHA-1", .size = "20", .broken = true },
    .{ .name = "sha256", .stream = "Sha256", .prose = "SHA-256", .size = "32" },
    .{ .name = "sha384", .stream = "Sha384", .prose = "SHA-384", .size = "48" },
    .{ .name = "sha512", .stream = "Sha512", .prose = "SHA-512", .size = "64" },
};

fn constructorFix(c: *Checker, e: *const ast.Expr, stream: ?[]const u8, exact: bool) !Checker.Fix {
    const path = "std::crypto";
    var edit: Checker.Edit = .of(e, "");
    edit.import = path;
    const m = c.file.modules.find(path).?;
    const module = try c.file.fixModule(c.arena, m);
    edit.text = try c.print("{s}::{s}.new()", .{ module.name, stream orelse "Sha256" });
    if (!exact) edit.note = if (stream == null)
        ", choosing the type that names the algorithm you need"
    else
        ", binding its result as the running state";
    return c.fixIf(exact, edit);
}

/// Go, Rust, Python, Node and OpenSSL constructors. Only edit a call whose
/// discarded arguments are just the algorithm name, not an existing context.
fn streamConstructor(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    const eq = std.mem.eql;
    var algorithm: []const u8 = "";
    var exact = s.args.len == 0;
    var named_arg: ?*const ast.Expr = null;
    if (eq(u8, s.qualifier, "hashlib")) {
        if (!exact) return false; // hashlib.sha256(bytes) is the one-shot habit.
        algorithm = s.name;
    } else if (eq(u8, s.name, "createHash")) {
        exact = false;
        if (s.args.len == 1 and s.args[0].stripParens().kind == .string) {
            named_arg = s.args[0];
            algorithm = s.args[0].stripParens().kind.string;
            exact = true;
        }
    } else if (std.mem.startsWith(u8, s.name, "EVP_DigestInit")) {
        exact = false;
        if (s.args.len >= 2) {
            const a = s.args[1].stripParens();
            if (a.kind == .call and a.kind.call.args.len == 0 and std.mem.startsWith(u8, a.kind.call.callee.text, "EVP_")) {
                const name = a.kind.call.callee.text;
                if (c.findFn(name) == null and c.findLocal(name) == null) {
                    named_arg = s.args[1];
                    algorithm = name[4..];
                }
            }
        }
    } else if (eq(u8, s.name, "SHA256_Init")) {
        algorithm = "sha256";
    } else if (eq(u8, s.name, "New384")) {
        if (!eq(u8, s.qualifier, "sha512")) return false;
        algorithm = "sha384";
    } else {
        if (c.table.findType(c.file, s.qualifier)) |i| {
            // A program's own Sha256 has its own constructor, not crypto's.
            if (streamOf(c, i) == null or s.form != .path) return false;
        } else if (c.namesType(s.qualifier)) return false;
        algorithm = lastName(s.qualifier);
    }
    const stream = streamName(algorithm);
    if (stream == null and named_arg == null and !eq(u8, s.name, "createHash") and !std.mem.startsWith(u8, s.name, "EVP_DigestInit")) return false;
    for (s.args) |a| if (a != named_arg) try c.argAlone(a);
    // `Shape.dot` sees the parser's recovery of `Type::new` as a dot call.
    const what = if (s.form == .dot and s.module == null) try c.print("there is no `{s}`", .{c.source(s.e)[0 .. s.name_at + s.name.len - s.e.start]}) else try s.missing(c);
    try c.reportFix(s.missingAt(), "digest-constructor", try c.print("{s}: a streaming digest starts with `new()` on its hash type", .{what}), try constructorFix(c, s.e, stream, exact and stream != null));
    return true;
}

fn streamName(name: []const u8) ?[]const u8 {
    for (named_hashes) |hash| if (std.ascii.eqlIgnoreCase(name, hash.name)) return hash.stream;
    return null;
}

fn streamOf(c: *Checker, i: u32) ?[]const u8 {
    const info = c.table.typeAt(i).*;
    if (!info.src.in_std or !std.mem.startsWith(u8, info.name, "crypto::")) return null;
    return streamName(lastName(info.name));
}

const update_digest = "a streaming digest takes another piece with `->update`";
const read_digest = "a streaming digest is read with `.digest()` without ending the stream";

fn opensslStreamCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    const update = std.mem.eql(u8, s.name, "SHA256_Update");
    const msg = try c.print("{s}: {s}", .{ try s.missing(c), if (update) update_digest else read_digest });
    const fix = if (update and s.args.len == 3)
        try c.print("write `{s}->update({s}[..<{s}])`, with the state made by `crypto::Sha256.new()`", .{ try c.receiverText(s.args[0]), try c.receiverText(s.args[1]), try c.boundText(s.args[2]) })
    else if (update)
        "write `h->update(bytes)` with `h` made by `crypto::Sha256.new()`"
    else
        "write `h.digest()` with `h` made by `crypto::Sha256.new()`, and use the returned bytes as the digest";
    try c.report(s.missingAt(), "digest-method", msg, fix);
    return true;
}

fn streamMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    if (c.src.in_std) return false;
    const eq = std.mem.eql;
    const info = c.table.typeAt(m.s).*;
    if (info.src.in_std and eq(u8, info.name, hash_algorithm) and !m.on_type and eq(u8, m.name.text, "new")) {
        const stream = literalStream(c, m);
        for (m.args) |a| try c.argAlone(a);
        try c.reportFix(m.name.start, "digest-constructor", "a `crypto::HashAlgorithm` names a hash at run time; a streaming digest starts with `new()` on its hash type", try constructorFix(c, m.e, stream, stream != null and m.args.len == 0));
        return true;
    }
    const stream = streamOf(c, m.s) orelse return false;
    if (m.on_type) {
        if (!eq(u8, m.name.text, "init")) return false;
        for (m.args) |a| try c.argAlone(a);
        try c.reportFix(m.name.start, "digest-constructor", "a streaming digest starts with `new()` on its hash type", try constructorFix(c, m.e, stream, m.args.len == 0));
        return true;
    }
    const update = isOneOf(m.name.text, &.{ "Write", "write", "add" });
    const sum = eq(u8, m.name.text, "Sum");
    if (!update and !sum and !isOneOf(m.name.text, &.{ "finalize", "final", "finish", "sum" })) return false;
    const nil = sum and m.args.len == 1 and eq(u8, c.source(m.args[0]), "nil");
    var bytes = update and m.args.len == 1;
    if (!nil) for (m.args) |a| {
        const t = try c.argAloneType(a);
        const k = a.stripParens().kind;
        bytes = bytes and k != .borrow_mut and k != .give and
            (t == .string or (c.table.list.sliceItem(t) orelse c.table.list.itemsOf(t) orelse .err) == .u8);
    };
    const receiver = try c.receiverText(m.object);
    const text = if (update) try c.print("{s}->update({s})", .{ receiver, if (bytes) c.source(m.args[0]) else "bytes" }) else try c.print("{s}.digest()", .{receiver});
    const msg = try c.print("`{s}` has no `{s}`: {s}", .{ try c.named(c.table.typeAt(m.s).*), m.name.text, if (update) update_digest else read_digest });
    var edit = m.edit(text);
    const exact = if (update) blk: {
        const p = try c.pathOf(m.object);
        const mutable = if (p.local) |i| c.locals.items[i].mutable else false;
        if (!mutable) edit.note = ", with the stream held in a `var` or borrowed with `mut`";
        if (!bytes) edit.note = try c.print("{s}, passing the piece as `[]u8`", .{edit.note});
        break :blk mutable and bytes;
    } else m.args.len == 0 or nil;
    try c.reportFix(m.name.start, "digest-method", msg, try c.fixIf(exact, edit));
    return true;
}

/// A field of a value may share a variant's name (as `opts.sha256`); only the
/// enum type itself names a variant whose algorithm is known here.
fn literalStream(c: *Checker, m: habits.Method) ?[]const u8 {
    const object = m.object.stripParens();
    if (object.kind != .field) return null;
    const base = object.kind.field.object.stripParens();
    if (base.kind != .name or c.findLocal(base.kind.name) != null or c.findConst(base.kind.name) != null) return null;
    if (c.table.findType(c.file, base.kind.name) != m.s) return null;
    return streamName(object.kind.field.name.text);
}

/// Another language's hash of bytes, `s`, as `hashlib.md5(b)`, `checksum::sha1(b)` or Go's
/// `sha1.Sum(b)` and `sha512.Sum384(b)`: `crypto::md5(b)`, of a fixed size.
fn namedHashCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    // Go's `Sum` is its package's; `Sum384` names its own.
    const name = if (std.mem.eql(u8, s.name, "Sum"))
        lastName(s.qualifier)
    else if (std.mem.startsWith(u8, s.name, "Sum"))
        try c.print("sha{s}", .{s.name["Sum".len..]})
    else
        s.name;
    const hash = for (named_hashes) |h| {
        if (std.mem.eql(u8, h.name, name)) break h;
    } else return false;
    for (s.args) |a| try c.argAlone(a);
    const why = if (hash.broken) try c.print(", for a format that requires {s}: it no longer resists collisions; use `crypto::sha256` when collision resistance matters", .{hash.prose}) else "";
    const message = try c.print("{s}: the {s} of bytes is `crypto::{s}(bytes)`, a `[{s}]u8`{s}", .{ try s.missing(c), hash.prose, name, hash.size, why });
    const crypto = try c.file.fixModule(c.arena, c.file.modules.find("std::crypto").?);
    if (s.args.len != 1) {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("write `{s}::{s}(bytes)`{s}", .{ crypto.name, name, try crypto.hint(c.arena) }));
        return true;
    }
    const text = try c.print("{s}::{s}({s})", .{ crypto.name, name, c.source(s.args[0]) });
    const note = try c.print(", a `[{s}]u8`, which `List<u8>.from(…)` makes a list where one is needed", .{hash.size});
    const replacement: diag.Piece = .{ .start = s.e.start, .end = s.e.end, .text = text };
    if (try crypto.importLine(c.arena)) |line| if (try c.file.replaceUnusedImport(c.arena, replacement, line)) |swap| {
        try c.reportFix(s.missingAt(), "unknown-function", message, .{
            .text = try c.print("write `{s}`{s}, and replace `{s}` with `{s}`", .{ text, note, swap.old_line, line }),
            .edit = swap.edit,
        });
        return true;
    };
    try c.reportEdit(s.missingAt(), "unknown-function", message, .{ .start = s.e.start, .end = s.e.end, .text = text, .import = "std::crypto", .note = note });
    return true;
}

/// `crypto::HashAlgorithm.Md5`, `name` of the enum `info`, which has none: no keyed job of
/// `std` takes MD5, and its hash of bytes is `crypto::md5(bytes)`. Reports it; returns
/// whether it did.
pub fn variantHabit(c: *Checker, info: anytype, name: ast.Name) !bool {
    if (!info.src.in_std or !std.mem.eql(u8, info.name, hash_algorithm) or !habits.eqlLoose(name.text, "md5")) return false;
    try c.report(name.start, "unknown-variant", try c.print("`{s}` has no variant `{s}`: MD5 is broken against collisions, and no keyed job of `std::crypto` takes it", .{ hash_algorithm, name.text }), try c.print("write `{s}.Sha256`, or `{s}.Sha1` where a protocol names it, as TOTP does; the MD5 of bytes, for a format that names it, is `crypto::md5(bytes)`, a `[16]u8`", .{ hash_algorithm, hash_algorithm }));
    return true;
}

/// A keyed job as `std::crypto` wrote it before, called on its algorithm, as
/// `hash.hmac(key, message)`: its arguments, `count`, and the key's place among them.
const Keyed = struct {
    name: []const u8,
    count: usize,
    key: usize = 0,
    /// The parameters after the algorithm in the key's call, as `message`.
    rest: []const u8,
};

const keyed = [_]Keyed{
    .{ .name = "hmac", .count = 2, .rest = "message" },
    .{ .name = "verify_hmac", .count = 3, .rest = "message, tag" },
    .{ .name = "hkdf", .count = 4, .rest = "salt, info, n" },
    // `hkdf_extract(salt, secret)`: the salt first.
    .{ .name = "hkdf_extract", .count = 2, .key = 1, .rest = "salt" },
    .{ .name = "hkdf_expand", .count = 3, .rest = "info, n" },
};

/// Whether `t` is `std::crypto`'s `Secret`.
fn isSecret(c: *Checker, t: Type) bool {
    const s = t.namedIndex() orelse return false;
    const info = c.table.typeAt(s).*;
    return info.src.in_std and std.mem.eql(u8, info.name, "crypto::Secret");
}

/// `alg.hmac(key, m)`, `m`, on a `crypto::HashAlgorithm`, which has no `hmac`: a keyed job is
/// a function of its key, the algorithm its first argument, `key.hmac(alg, m)`; so are
/// `verify_hmac`, `hkdf`, `hkdf_extract(salt, secret)` and `hkdf_expand(prk, info, n)`.
fn keyedOnAlgorithm(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    if (!info.src.in_std or !std.mem.eql(u8, info.name, hash_algorithm)) return false;
    const job = for (keyed) |k| {
        if (std.mem.eql(u8, k.name, m.name.text)) break k;
    } else return false;
    const given = try c.argsAlone(m.args);
    const key = job.key;
    const alg = if (m.on_type) "alg" else try c.receiverText(m.object);
    const message = try c.print("`{s}` has no function `{s}`: a keyed job is a function of its key, a `crypto::Secret`, and the algorithm its first argument, as in `key.{s}(alg, {s})`", .{ hash_algorithm, job.name, job.name, job.rest });
    // A key of bytes is made a `Secret`, as Go's `hmac.New(sha256.New, key)` takes bytes.
    const t = if (m.args.len == job.count) given.types[key] else Type.err;
    const bytes = t == .string or c.table.list.itemsOf(t) == .u8;
    if (m.on_type or (!isSecret(c, t) and !bytes)) {
        try c.report(m.name.start, "unknown-function", message, try c.print("write `key.{s}({s}, {s})`, `key` a `crypto::Secret`: `crypto::Secret.from(bytes)` makes one of bytes", .{ job.name, alg, job.rest }));
        return true;
    }
    var text: std.ArrayList(u8) = .empty;
    const written = c.source(m.args[key]);
    if (bytes) try text.print(c.arena, "crypto::Secret.from({s})", .{written}) else try text.appendSlice(c.arena, try c.receiverText(m.args[key]));
    try text.print(c.arena, ".{s}({s}", .{ job.name, alg });
    for (m.args, 0..) |a, i| if (i != key) try text.print(c.arena, ", {s}", .{c.source(a)});
    try text.append(c.arena, ')');
    try c.reportEdit(m.name.start, "unknown-function", message, .{ .start = m.e.start, .end = m.e.end, .text = text.items, .import = "std::crypto" });
    return true;
}

/// `crypto::HashAlgorithm.Sha256.digest(b)`, `a`, its hash named where it is written:
/// `crypto::sha256(b)`, of a fixed size. A `HashAlgorithm` is for a hash chosen at run time.
fn literalDigest(c: *Checker, a: habits.Args) habits.Error!bool {
    const r = a.receiver orelse return false;
    if (r.kind != .variant or a.args.len != 1 or a.e.kind != .method_call) return false;
    const s = r.type.namedIndex() orelse return false;
    const variant = c.table.typeAt(s).variants.?[r.kind.variant.index].name.text;
    const object = stripParens(a.e.kind.method_call.object);
    const written = c.source(object);
    // `crypto::` or `std::crypto::` as written, or nothing where the type is named bare.
    const qualifier = if (std.mem.indexOf(u8, written, "HashAlgorithm")) |k| written[0..k] else "crypto::";
    const name, const size = if (std.mem.eql(u8, variant, "Sha1"))
        .{ "sha1", "20" }
    else if (std.mem.eql(u8, variant, "Sha256"))
        .{ "sha256", "32" }
    else if (std.mem.eql(u8, variant, "Sha384"))
        .{ "sha384", "48" }
    else if (std.mem.eql(u8, variant, "Sha512"))
        .{ "sha512", "64" }
    else
        return false;
    try c.argAlone(a.args[0]);
    const call = try c.print("{s}{s}({s})", .{ qualifier, name, c.source(a.args[0]) });
    try c.reportEdit(object.start, "named-digest", try c.print("`{s}` names its hash where it is written: the hash of bytes is `{s}`, a `[{s}]u8`; a `crypto::HashAlgorithm` names a hash chosen at run time, as a TLS suite's", .{ written, call, size }), .{ .start = a.e.start, .end = a.e.end, .text = call, .import = "std::crypto", .note = try c.print(", a `[{s}]u8`, which `List<u8>.from(…)` makes a list where one is needed", .{size}) });
    return true;
}

/// `v` past a view of its bytes, as a `List<u8>` compared with a `[]u8` is.
fn pastViews(v: *C.Expr) *C.Expr {
    var x = v;
    while (true) x = switch (x.kind) {
        .as_slice, .array_slice, .str_bytes => |o| o,
        else => return x,
    };
}

/// The call of `std::crypto`'s `hmac` that `v`, a side of a comparison, is, past a view of
/// its bytes; null for another.
fn hmacCall(c: *Checker, v: *C.Expr) ?*C.Expr {
    const x = pastViews(v);
    if (x.kind != .call or x.kind.call.through != null) return null;
    const sig = c.table.sigAt(x.kind.call.func).*;
    if (!sig.src.in_std or !std.mem.eql(u8, sig.name, "crypto::Secret.hmac")) return null;
    return x;
}

/// The `hmac` call `v`, a side of a comparison, holds: itself, or an argument of a call that
/// encodes it, text or bytes, as `hex::encode(key.hmac(alg, m))`; and whether it was encoded.
fn taggedSide(c: *Checker, v: *C.Expr) ?struct { encoded: bool } {
    if (hmacCall(c, v) != null) return .{ .encoded = false };
    const x = pastViews(v);
    if (x.kind != .call or x.kind.call.through != null) return null;
    if (x.type != .string and c.table.list.itemsOf(x.type) != .u8) return null;
    for (x.kind.call.args) |arg| if (hmacCall(c, arg) != null) return .{ .encoded = true };
    return null;
}

/// The method call `hmac(…)` in `e`, as written: `e` itself, or the argument of the call `e`
/// that is one.
fn hmacWritten(e: *const ast.Expr) ?*const ast.Expr {
    const x = stripParens(e);
    if (x.kind == .method_call and std.mem.eql(u8, x.kind.method_call.name.text, "hmac")) return x;
    const args = switch (x.kind) {
        .call => |k| k.args,
        .path_call => |k| k.args,
        .method_call => |k| k.args,
        else => return null,
    };
    for (args) |a| if (hmacWritten(a)) |h| return h;
    return null;
}

/// `==` or `!=`, `op` at `op_start`, `e`, on an HMAC tag, `key.hmac(alg, m)`, or its encoding,
/// as `hex::encode(key.hmac(alg, m))`: `==` stops at the first byte that differs, so a tag
/// received is checked by `key.verify_hmac(alg, m, tag)`. Reports it; returns whether it did.
pub fn tagCompare(c: *Checker, e: *const ast.Expr, op: ast.BinOp, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, lhs: *C.Expr, rhs: *C.Expr) habits.Error!bool {
    for ([_]*C.Expr{ lhs, rhs }, [_]*const ast.Expr{ l, r }, [_]*const ast.Expr{ r, l }) |v, side, other| {
        const tagged = taggedSide(c, v) orelse continue;
        const call = (hmacWritten(side) orelse continue).kind.method_call;
        const key = try c.receiverText(call.object);
        const alg = if (call.args.len == 2) c.source(call.args[0]) else "alg";
        const msg = if (call.args.len == 2) c.source(call.args[1]) else "message";
        const why = try c.print("`{s}` stops at the first byte that differs, which tells whoever times it how many were right: a tag received is checked by its key, in a time that depends on its length alone", .{op.symbol()});
        if (tagged.encoded) {
            try c.report(op_start, "tag-compare", try c.print("`{s}` compares an HMAC tag's encoding: {s}", .{ c.source(e), why }), try c.print("decode the tag received to its bytes, `tag`, then check it with `try {s}.verify_hmac({s}, {s}, tag)`, a `crypto::CryptoError.BadTag` where it isn't the message's", .{ key, alg, msg }));
            return true;
        }
        const test_ = if (op == .eq) "==" else "!=";
        try c.reportEdit(op_start, "tag-compare", try c.print("`{s}` compares an HMAC tag: {s}", .{ c.source(e), why }), .{
            .start = e.start,
            .end = e.end,
            .text = try c.print("{s}.verify_hmac({s}, {s}, {s}).error {s} null", .{ key, alg, msg, c.source(other), test_ }),
            .note = try c.print("; or `try {s}.verify_hmac({s}, {s}, {s})` on its own line, where the function may give a `crypto::CryptoError`", .{ key, alg, msg, c.source(other) }),
        });
        return true;
    }
    return false;
}

/// The bits of the hash `text` names, as `crypto::HashAlgorithm.Sha256` or Go's
/// `crypto.SHA384`: "256", "384" or "512"; null for another, as a variable.
fn hashBits(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "256", "384", "512" }) |bits| {
        if (text.len < 6) return null;
        const tail = text[text.len - 6 ..];
        if (std.ascii.eqlIgnoreCase(tail[0..3], "sha") and std.mem.eql(u8, tail[3..], bits)) return bits;
    }
    return null;
}

/// A signature's algorithm in a fix: `code`, `crypto::SignatureAlgorithm.<family>Sha256<form>`
/// for the hash `hash` names, else `alg`, which `note` says the three of.
const Algorithm = struct { code: []const u8, note: []const u8 };

fn algorithmText(c: *Checker, family: []const u8, hash: ?[]const u8, form: []const u8) habits.Error!Algorithm {
    if (hash) |bits| return .{ .code = try c.print("crypto::SignatureAlgorithm.{s}Sha{s}{s}", .{ family, bits, form }), .note = "" };
    return .{ .code = "alg", .note = try c.print(", `alg` `crypto::SignatureAlgorithm.{s}Sha256{s}`, `{s}Sha384{s}` or `{s}Sha512{s}` by the hash", .{ family, form, family, form, family, form }) };
}

/// The text of argument `k` of `s`, or `default` where it has fewer.
fn argText(c: *Checker, s: Shape, k: usize, default: []const u8) []const u8 {
    return if (k < s.args.len) c.source(s.args[k]) else default;
}

/// `crypto::verify_ecdsa_p256(point, hash, m, sig)`, `verify_ecdsa_p384`,
/// `verify_rsa_pkcs1(modulus, exponent, hash, m, sig)` and `verify_rsa_pss(modulus, exponent,
/// hash, salt, m, sig)`, `s`, the functions before the key's: a `crypto::PublicKey` made once,
/// checked as it is made, then `key.verify(alg, m, sig)`. Two statements, the first naming the
/// key: words, no edit.
fn partsVerifyCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    const name = s.name;
    const message = try c.print("{s}: a signature is checked by its key, a `crypto::PublicKey` made once by a constructor that checks it, then `key.verify(alg, message, signature)`, whose algorithm names the hash and the signature's form", .{try s.missing(c)});
    const ecdsa = std.mem.startsWith(u8, name, "verify_ecdsa_");
    const make, const hash_at: usize, const rest: usize = if (ecdsa) made: {
        const point = argText(c, s, 0, "point");
        const half: []const u8 = if (std.mem.endsWith(u8, name, "p384")) "49" else "33";
        const curve: []const u8 = if (std.mem.endsWith(u8, name, "p384")) "p384" else "p256";
        break :made .{ try c.print("crypto::PublicKey.{s}({s}[1..<{s}], {s}[{s}..])", .{ curve, point, half, point, half }), 1, 2 };
    } else .{ try c.print("crypto::PublicKey.rsa({s}, {s})", .{ argText(c, s, 0, "modulus"), argText(c, s, 1, "exponent") }), 2, if (std.mem.eql(u8, name, "verify_rsa_pss")) 4 else 3 };
    const hash = if (hash_at < s.args.len) hashBits(c.source(s.args[hash_at])) else null;
    const alg = if (ecdsa)
        try algorithmText(c, "Ecdsa", hash, "Der")
    else if (std.mem.eql(u8, name, "verify_rsa_pss"))
        try algorithmText(c, "RsaPss", hash, "")
    else
        try algorithmText(c, "RsaPkcs1", hash, "");
    const why: []const u8 = if (ecdsa) ", x then y after the point's `0x04`" else "";
    const salt: []const u8 = if (std.mem.eql(u8, name, "verify_rsa_pss")) ", RSA-PSS's salt the hash's length" else "";
    try c.report(s.missingAt(), "unknown-function", message, try c.print("make the key, `let key = try {s}`{s}, then write `try key.verify({s}, {s}, {s})`{s}{s}", .{ make, why, alg.code, argText(c, s, rest, "message"), argText(c, s, rest + 1, "signature"), alg.note, salt }));
    return true;
}

/// Go's `ecdsa.VerifyASN1(pub, hash, sig)`, `ecdsa.Verify(pub, hash, r, s)`,
/// `rsa.VerifyPKCS1v15(pub, hash, hashed, sig)` and `rsa.VerifyPSS(pub, hash, digest, sig,
/// opts)`; Node's `crypto.verify(alg, data, key, sig)`, `s`: the key's `key.verify(alg,
/// message, signature)`, which hashes the message itself; `try` where Go's gives an error (RSA's),
/// `.error == null` where it gives a `bool` (ECDSA's, Node's).
fn goVerifyCall(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    const message = try c.print("{s}: a signature is checked by its key, a `crypto::PublicKey`, as `key.verify(alg, message, signature)`, given the message, which the algorithm hashes, not its hash", .{try s.missing(c)});
    const q = lastName(s.qualifier);
    const go_rsa = std.mem.eql(u8, q, "rsa");
    const go_ecdsa = std.mem.eql(u8, q, "ecdsa");
    if (!(go_rsa or go_ecdsa) or s.args.len < 3) {
        try c.report(s.missingAt(), "unknown-function", message, "make the key with `crypto::PublicKey.rsa(modulus, exponent)`, `crypto::PublicKey.p256(x, y)` or `crypto::PublicKey.p384(x, y)`, then write `try key.verify(crypto::SignatureAlgorithm.EcdsaSha256Der, message, signature)`, or `key.verify(…).error == null` for a `bool`, the algorithm one of `crypto::SignatureAlgorithm`'s");
        return true;
    }
    // Go's: the key, then for RSA the hash function and the digest, for ECDSA the digest.
    const key = c.source(s.args[0]);
    const pss = habits.eqlLoose(s.name, "verifypss");
    const raw = go_ecdsa and habits.eqlLoose(s.name, "verify");
    const alg = if (go_ecdsa)
        try algorithmText(c, "Ecdsa", null, if (raw) "Raw" else "Der")
    else
        try algorithmText(c, if (pss) "RsaPss" else "RsaPkcs1", hashBits(c.source(s.args[1])), "");
    const digest = if (go_rsa) argText(c, s, 2, "digest") else c.source(s.args[1]);
    const sig = if (raw) "rs" else if (go_rsa) argText(c, s, 3, "signature") else c.source(s.args[2]);
    const note: []const u8 = if (raw) ", and `rs` r then s, each the curve's size" else if (pss) ", RSA-PSS's salt the hash's length" else "";
    const call = if (go_ecdsa)
        try c.print("{s}.verify({s}, message, {s}).error == null", .{ key, alg.code, sig })
    else
        try c.print("try {s}.verify({s}, message, {s})", .{ key, alg.code, sig });
    try c.report(s.missingAt(), "unknown-function", message, try c.print("write `{s}`, `{s}` a `crypto::PublicKey` and `message` the bytes `{s}` is the hash of{s}{s}", .{ call, key, digest, alg.note, note }));
    return true;
}

/// A signature's algorithm as another name says it: its family, the bits of its hash, and,
/// for ECDSA, its form where the name says it.
const Named = struct {
    family: enum { pkcs1, pss, ecdsa },
    bits: []const u8,
    form: ?enum { der, raw },

    /// Its `crypto::SignatureAlgorithm` variant, as `EcdsaSha256Raw`; null for ECDSA's with no
    /// form, or a hash `std::crypto` doesn't sign with.
    fn variant(n: Named, c: *Checker) habits.Error!?[]const u8 {
        if (!isOneOf(n.bits, &.{ "256", "384", "512" })) return null;
        return switch (n.family) {
            .pkcs1 => try c.print("RsaPkcs1Sha{s}", .{n.bits}),
            .pss => try c.print("RsaPssSha{s}", .{n.bits}),
            .ecdsa => if (n.form) |f| try c.print("EcdsaSha{s}{s}", .{ n.bits, if (f == .der) "Der" else "Raw" }) else null,
        };
    }
};

/// What `name` names, as ring's `ECDSA_P256_SHA256_FIXED` and `RSA_PKCS1_2048_8192_SHA256`,
/// JOSE's `ES256`, X.509's `sha256WithRSAEncryption`, an ECDSA one with no form,
/// `EcdsaSha256`; null for a name that isn't a signature's algorithm.
fn namedAlgorithm(c: *Checker, name: []const u8) habits.Error!?Named {
    var low: std.ArrayList(u8) = .empty;
    for (name) |ch| if (ch != '_' and ch != '-') try low.append(c.arena, std.ascii.toLower(ch));
    const w = low.items;
    // JOSE's `RS256`, `PS256`, `ES256`.
    if (w.len == 5 and isOneOf(w[2..], &.{ "256", "384", "512" })) {
        if (std.mem.startsWith(u8, w, "rs")) return .{ .family = .pkcs1, .bits = w[2..], .form = null };
        if (std.mem.startsWith(u8, w, "ps")) return .{ .family = .pss, .bits = w[2..], .form = null };
        if (std.mem.startsWith(u8, w, "es")) return .{ .family = .ecdsa, .bits = w[2..], .form = .raw };
    }
    const family: @FieldType(Named, "family") = if (std.mem.indexOf(u8, w, "pss") != null)
        .pss
    else if (std.mem.indexOf(u8, w, "ecdsa") != null)
        .ecdsa
    else if (std.mem.indexOf(u8, w, "rsa") != null or std.mem.indexOf(u8, w, "pkcs1") != null)
        .pkcs1
    else
        return null;
    const at = (std.mem.lastIndexOf(u8, w, "sha") orelse return null) + 3;
    var end = at;
    while (end < w.len and std.ascii.isDigit(w[end])) end += 1;
    if (end == at) return null;
    const form: ?@typeInfo(@FieldType(Named, "form")).optional.child = if (std.mem.indexOf(u8, w, "fixed") != null or std.mem.indexOf(u8, w, "p1363") != null or std.mem.indexOf(u8, w, "raw") != null)
        .raw
    else if (std.mem.indexOf(u8, w, "asn1") != null or std.mem.indexOf(u8, w, "der") != null)
        .der
    else
        null;
    return .{ .family = family, .bits = try c.arena.dupe(u8, w[at..end]), .form = form };
}

/// Reports `named`, another name of a signature's algorithm written as `written` at `at`,
/// whose `crypto::SignatureAlgorithm` variant is written by an edit of `span` as `prefix`
/// then its name: the variant, or, where it names no hash `std::crypto` signs with or an ECDSA
/// one with no form, what to write. `what` is the error's start, `code` its code.
fn reportNamed(c: *Checker, code: []const u8, named: Named, at: u32, span: [2]u32, prefix: []const u8, what: []const u8) habits.Error!void {
    if (!isOneOf(named.bits, &.{ "256", "384", "512" })) {
        try c.report(at, code, try c.print("{s}: a signature's hash is SHA-256, SHA-384 or SHA-512, and SHA-{s} signs none", .{ what, named.bits }), try c.print("write {s}", .{switch (named.family) {
            .pkcs1 => "`crypto::SignatureAlgorithm.RsaPkcs1Sha256`, `RsaPkcs1Sha384` or `RsaPkcs1Sha512`, as the signer's",
            .pss => "`crypto::SignatureAlgorithm.RsaPssSha256`, `RsaPssSha384` or `RsaPssSha512`, as the signer's",
            .ecdsa => "`crypto::SignatureAlgorithm.EcdsaSha256Der`, `EcdsaSha384Der` or `EcdsaSha512Der`, as the signer's, or the `Raw` one for r then s",
        }}));
        return;
    }
    const variant = try named.variant(c) orelse {
        try c.report(at, code, try c.print("{s}: every ECDSA name states its signature's form, DER's ECDSA-Sig-Value, as X.509 and TLS send it, or r then s, as JOSE's `ES{s}`", .{ what, named.bits }), try c.print("write `crypto::SignatureAlgorithm.EcdsaSha{s}Der` for DER, or `crypto::SignatureAlgorithm.EcdsaSha{s}Raw` for r then s", .{ named.bits, named.bits }));
        return;
    };
    const curve: []const u8 = if (named.family == .ecdsa) "; the curve is the key's" else "";
    try c.reportEdit(at, code, try c.print("{s}: a signature's algorithm is named by its family, its hash and, for ECDSA, its form, as `{s}`{s}", .{ what, variant, curve }), .{ .start = span[0], .end = span[1], .text = try c.print("{s}{s}", .{ prefix, variant }) });
}

/// `crypto::SignatureAlgorithm.X`, `name`, a variant it lacks that another name of a
/// signature's algorithm is, as ring's `ECDSA_P256_SHA256_FIXED` (`EcdsaSha256Raw`), JOSE's
/// `ES256`, or an ECDSA one with no form, `EcdsaSha256`. Reports it; returns whether it did.
pub fn signatureVariant(c: *Checker, info: anytype, name: ast.Name) habits.Error!bool {
    if (!info.src.in_std or !std.mem.eql(u8, info.name, "crypto::SignatureAlgorithm")) return false;
    const named = try namedAlgorithm(c, name.text) orelse return false;
    try reportNamed(c, "unknown-variant", named, name.start, .{ name.start, @intCast(name.start + name.text.len) }, "", try c.print("`crypto::SignatureAlgorithm` has no variant `{s}`", .{name.text}));
    return true;
}

/// `crypto::X`, a constant `std::crypto` lacks, written `module::name` from `start` to `end`,
/// that another name of a signature's algorithm is, as ring's `crypto::ECDSA_P256_SHA256_ASN1`:
/// `crypto::SignatureAlgorithm.EcdsaSha256Der`. Reports it; returns whether it did.
pub fn signatureConstant(c: *Checker, start: u32, end: u32, at: u32, module: []const u8, name: []const u8) habits.Error!bool {
    const named = try namedAlgorithm(c, name) orelse return false;
    try reportNamed(c, "unknown-name", named, at, .{ start, end }, try c.print("{s}::SignatureAlgorithm.", .{module}), try c.print("`std::crypto` has no constant `{s}`", .{name}));
    return true;
}
