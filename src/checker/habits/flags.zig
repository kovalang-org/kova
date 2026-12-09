//! Command-line flags: foreign module and schema names and older parser spellings.

const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const Type = @import("../../checked.zig").Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const ImportRow = @import("types.zig").ImportRow;

pub const import_rows = [_]ImportRow{
    .{ .names = &.{ "std::flag", "std::cli", "std::args", "std::getopt", "std::argparse" }, .fix = .{ .handler = reportImport } },
};

pub const path = "std::flags";

pub const call_rows = [_]habits.Row{
    .{ .module = path, .names = &.{ "string", "int", "bool", "parse" }, .handler = schemaCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = parserMethod },
};

/// An unknown import naming another language's command-line parser.
fn reportImport(diags: *diag.List, src: *const diag.Source, imports: []const ast.Import, imp: ast.Import) error{OutOfMemory}!void {
    const message = try diags.print("there is no module `{s}`: `std::flags` reads command-line flags and positionals", .{imp.path});
    const end: u32 = imp.start + @as(u32, @intCast(imp.path.len));
    const conflict = for (imports) |other| {
        if (std.mem.eql(u8, other.last, "flags") or std.mem.eql(u8, other.binds(), "flags")) break true;
    } else false;
    const exact = std.mem.startsWith(u8, src.text[imp.start..], imp.path);
    // Changing the import alone is an edit only where the file already names `flags`.
    if (imp.alias == null and !conflict and exact and ast.hasWord(src.text[end..], "flags") and !ast.hasWord(src.text[end..], imp.last)) {
        const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = imp.start, .end = end, .text = path }});
        try diags.addEdit(src, imp.start, "unknown-module", message, "write `import std::flags`", edit);
    } else {
        try diags.add(src, imp.start, "unknown-module", message, "use `import std::flags` and qualify its names with `flags::`");
    }
}

/// A type `std::flags` does not declare, and the name to use instead.
pub fn typeReplacement(module_path: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, module_path, path)) return null;
    if (isOneOf(name, &.{ "Reader", "FlagSet" })) return "Parser";
    if (std.mem.eql(u8, name, "Error")) return "FlagError";
    return null;
}

/// Go's registration calls: the parser owns no flag schema.
fn schemaCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    for (s.args) |arg| try c.argAlone(arg);
    const bind = try c.file.fixModule(c.arena, c.file.modules.find(path).?);
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: the parser reads conventions; your code decides which flags and values to accept", .{try s.missing(c)}), try c.print("write `var parser = {s}::Parser.with_program(args)`, then `for let arg = try parser->next()` and handle each flag or positional in the loop{s}", .{ bind.name, try bind.hint(c.arena) }));
    return true;
}

fn parserMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    if (!c.isStdType(Type.ofNamed(m.s), "flags::Parser")) return false;
    const object = c.source(m.object);
    const name = m.name.text;
    if (m.on_type and isOneOf(name, &.{ "new", "of", "from_args" })) {
        for (m.args) |arg| try c.argAlone(arg);
        const args = if (m.args.len == 1) c.source(m.args[0]) else "args";
        try c.report(m.name.start, "unknown-function", try c.print("`{s}` has no `{s}`: the constructor says whether the first argument is the program name", .{ object, name }), try c.print("write `{s}.with_program({s})` for main's arguments, or `{s}.without_program({s})` for arguments without the program name", .{ object, args, object, args }));
        return true;
    }
    if (!m.on_type and std.mem.eql(u8, name, "optional_value")) {
        for (m.args) |arg| try c.argAlone(arg);
        const call = m.e.kind.method_call;
        const text = try c.print("{s}->attached_value()", .{object});
        const message = "`flags::Parser` has no `optional_value`: an optional value is read only when attached to the flag";
        if (m.args.len == 0 and call.type_args == null) {
            try c.reportEdit(m.name.start, "unknown-function", message, m.edit(text));
        } else {
            try c.report(m.name.start, "unknown-function", message, try c.print("write `{s}`", .{text}));
        }
        return true;
    }
    return false;
}

/// Short and long names share the same variant, with dashes in the name.
pub fn variantHabit(c: *Checker, s: u32, name: ast.Name, use: @import("../match.zig").VariantUse) !bool {
    if (!isOneOf(name.text, &.{ "Long", "Short" }) or !c.isStdType(Type.ofNamed(s), "flags::Argument")) return false;
    const typ = try c.tn(Type.ofNamed(s));
    const message = try c.print("`{s}` has no variant `{s}`: `Flag.name` keeps its leading dashes", .{ typ, name.text });
    const rename_only = switch (use) {
        .pattern => true,
        .bare => false,
        .literal => |lit| lit.rest == null and lit.fields.len == 1 and std.mem.eql(u8, lit.fields[0].name.text, "name"),
    };
    if (!rename_only) {
        try c.report(name.start, "unknown-variant", message, try c.print("write a flag value as `{s}.Flag{{ name: \"-x\" }}` with its leading dashes", .{typ}));
        return true;
    }
    var fix = try c.fixOf(.{ .start = name.start, .end = @intCast(name.start + name.text.len), .text = "Flag" });
    fix.text = try c.print("write `{s}.Flag`", .{typ});
    try c.reportFix(name.start, "unknown-variant", message, fix);
    return true;
}
