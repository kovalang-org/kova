//! Process habits: other languages' ways to run a program, answered with `std::process`'s one
//! way, a `process::Command` and its `run` (design/effects.md, Processes): Go's `exec.Command`
//! and `cmd.Output()`, Rust's `Command::new` and `cmd.status()`, Python's `subprocess.run`
//! and `Popen`, Node's `child_process.execSync`, C's `system` and `popen`; `LookPath` and
//! `which` (`process::find_program`); `os.Setenv` (a child's is `command.env->put`); a
//! success read as a flag (`out.exit == process::Exit.Exited{ code: 0 }`); `Stdio::inherit()`
//! and `Stdin.Inherit`, `Stdout.Inherit` (this program's stream as a file); a child's stream
//! given the null device by its path (`process::Stdin.Empty`, `Stdout.Discard`); another
//! language's verb on a running child, `kill()` (`child.signal(std::Signal.Kill, io)`),
//! `try_wait()`, `id()`. This program's: `os.Environ()`, `os.environ` and `process.env`
//! (`env::all`); one variable of it, `os.Getenv(k)`, `std::env::var(k)`, `os.environ[k]`,
//! `os.environ.get(k)` and `process.env.K` (`env::get`); the command line, `os.Args`,
//! `sys.argv`, `process.argv`, `std::env::args()` and `process::args()` (`main`'s
//! `args`); `os.Getpid()` (`process::pid`), `os.Executable()` and `sys.executable`
//! (`process::executable`). And `os`, `sys` and `process` before a `.` that no habit
//! names: where their parts are.

const std = @import("std");
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const Piece = @import("../../diag.zig").Piece;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const isOneOf = @import("../helpers.zig").isOneOf;
const stripParens = @import("../helpers.zig").stripParens;
const lastName = @import("../tables.zig").lastName;

pub const call_rows = [_]habits.Row{
    // Go's `exec.Command(name, args…)` and Rust's `Command::new(name)`: the command alone.
    .{ .qualifiers = &.{"exec"}, .names = &.{ "Command", "CommandContext" }, .handler = commandCall },
    .{ .qualifiers = &.{"*"}, .names = &.{"new"}, .on_types = true, .handler = rustCommandCall },
    // Go's `exec.LookPath(name)`, Python's `shutil.which(name)`, Rust's `which::which(name)`.
    .{ .qualifiers = &.{ "", "exec", "shutil", "which", "os" }, .names = &.{ "LookPath", "which", "look_path", "lookpath" }, .handler = findCall },
    .{ .module = "std::process", .names = &.{ "which", "look_path", "lookup", "find", "find_executable", "LookPath" }, .handler = findCall },
    // Python's `subprocess.run(["git", "status"])`, `Popen`, `check_output`; Node's
    // `child_process.execSync("git status")`; C's `system("make")` and `popen("ls", "r")`.
    .{ .qualifiers = &.{"subprocess"}, .handler = runCall },
    .{ .qualifiers = &.{ "child_process", "childProcess" }, .handler = runCall },
    .{ .qualifiers = &.{""}, .names = &.{ "system", "popen", "execSync", "execFileSync", "spawnSync", "Popen", "check_output", "check_call" }, .handler = runCall },
    .{ .qualifiers = &.{"os"}, .names = &.{ "system", "popen", "StartProcess" }, .handler = runCall },
    .{ .module = "std::process", .names = &.{ "run", "exec", "execute", "system", "output", "spawn", "start", "call", "popen", "command", "shell" }, .handler = runCall },
    // Go's `os.Setenv(k, v)`, Rust's `env::set_var(k, v)`, C's `setenv` and `putenv`, and
    // `env::set(k, v)` of `std::env`: this program's environment never changes.
    .{ .qualifiers = &.{ "", "os" }, .names = &.{ "setenv", "putenv", "unsetenv", "Setenv", "Unsetenv", "Clearenv", "clearenv" }, .handler = setenvCall },
    .{ .qualifiers = &.{"env"}, .names = &.{ "set", "set_var", "remove_var", "unset", "remove", "put", "setenv" }, .handler = setenvCall },
    // Go's `os.Environ()`, Rust's `std::env::vars()`: the whole environment, `env::all(io)`.
    .{ .qualifiers = &.{"os"}, .names = &.{ "Environ", "environ" }, .handler = environCall },
    .{ .module = "std::env", .names = &.{ "vars", "vars_os", "environ", "Environ", "all_vars", "list" }, .handler = environCall },
    // Go's `os.Getenv(k)` and `os.LookupEnv(k)`, Python's `os.getenv(k, default)` and
    // `os.environ.get(k, default)`, C's `getenv(k)`, Rust's `std::env::var(k)`: one variable,
    // `env::get(k, io)`.
    .{ .qualifiers = &.{ "", "os" }, .names = &.{ "getenv", "Getenv", "LookupEnv", "secure_getenv" }, .handler = getenvCall },
    .{ .qualifiers = &.{"os.environ"}, .names = &.{"get"}, .handler = getenvCall },
    .{ .module = "std::env", .names = &.{ "var", "var_os", "getenv", "Getenv", "LookupEnv" }, .handler = getenvCall },
    // Rust's `std::env::args()`, and Node's `process.argv` called on `std::process`: the
    // command line, `main`'s `args`.
    .{ .module = "std::env", .names = &.{ "args", "args_os", "Args", "argv" }, .handler = argsCall },
    .{ .module = "std::process", .names = &.{ "args", "argv" }, .handler = argsCall },
    // Go's `os.Getpid()`, C's and Python's `getpid()`, Rust's `std::process::id()`; the
    // parent's, which has no function.
    .{ .qualifiers = &.{ "", "os", "unistd", "posix", "libc" }, .names = &.{ "getpid", "Getpid", "getppid", "Getppid" }, .handler = pidCall },
    .{ .module = "std::process", .names = &.{ "id", "getpid", "Getpid", "get_pid", "self_pid", "getppid", "Getppid", "parent_id", "ppid" }, .handler = pidCall },
    // Go's `os.Executable()`, Rust's `std::env::current_exe()`: `process::executable(io)`.
    .{ .qualifiers = &.{"os"}, .names = &.{ "Executable", "executable" }, .handler = executableCall },
    .{ .module = "std::env", .names = &.{ "current_exe", "executable", "exe_path", "executable_path" }, .handler = executableCall },
    // Rust's `Stdio::inherit()`, `Stdio::null()`, `Stdio::piped()`.
    .{ .qualifiers = &.{"*"}, .names = &.{ "inherit", "null", "piped" }, .on_types = true, .handler = stdioCall },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = commandMethod, .unless_field = false },
    .{ .handler = exitMethod },
    .{ .handler = childMethod },
};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{ "process::Command.run", "process::Child.open" }, .handler = nullDevice },
};

/// What `process::Command.run` is, after an error's start.
const what_run = "a program is run by a `process::Command`, plain data, and its `run`, which waits for its end and keeps what it wrote: `out.stdout`, `out.stderr`, and how it ended, `out.exit`";

/// The capability among `texts` of `types`, where one is.
fn ioOf(c: *Checker, texts: []const []const u8, types: []const Type) ?[]const u8 {
    for (texts, types) |x, t| if (c.table.list.capability(t) == .io) return x;
    return null;
}

/// `items` joined by `, `, in a list literal.
fn listOf(c: *Checker, items: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(c.arena, '[');
    for (items, 0..) |x, i| try out.print(c.arena, "{s}{s}", .{ if (i > 0) ", " else "", x });
    try out.append(c.arena, ']');
    return out.items;
}

/// The `process::Command.new(…)` that runs what another language's call, given `args` and
/// their `texts` and `types`, names: a list literal's first item and the rest, as Python's
/// `["git", "status"]`; else each `String` given, the first the program, as Go's
/// `exec.Command("git", "status")`, where `shell` is false; a line a shell reads, as C's
/// `system("make all")`, where it is true. Null where no `String` is given.
fn commandText(c: *Checker, args: []const *ast.Expr, texts: []const []const u8, types: []const Type, shell: bool) !?[]const u8 {
    if (args.len > 0) {
        const first = stripParens(args[0]);
        if (first.kind == .array_lit and first.kind.array_lit.len > 0) {
            const items = first.kind.array_lit;
            const rest = try c.arena.alloc([]const u8, items.len - 1);
            for (items[1..], rest) |x, *r| r.* = c.source(x);
            return try c.print("process::Command.new({s}, {s})", .{ c.source(items[0]), try listOf(c, rest) });
        }
    }
    // Node's `spawnSync("git", ["status"])`: the program, then a list literal of its arguments.
    if (args.len > 1 and types[0] == .string and stripParens(args[1]).kind == .array_lit) {
        return try c.print("process::Command.new({s}, {s})", .{ texts[0], c.source(stripParens(args[1])) });
    }
    var strings: std.ArrayList([]const u8) = .empty;
    for (texts, types) |x, t| if (t == .string) try strings.append(c.arena, x);
    if (strings.items.len == 0) return null;
    if (shell) return try c.print("process::Command.new(\"sh\", [\"-c\", {s}])", .{strings.items[0]});
    return try c.print("process::Command.new({s}, {s})", .{ strings.items[0], try listOf(c, strings.items[1..]) });
}

/// Whether another language's call by `name`, qualified by `q`, reads its one `String` as a
/// line a shell runs: C's `system` and `popen`, Node's `exec` and `execSync`, Python's
/// `getoutput`.
fn shellCall(q: []const u8, name: []const u8, args: []const *ast.Expr, types: []const Type) bool {
    for (args) |x| if (stripParens(x).kind == .array_lit) return false;
    if (isOneOf(name, &.{ "system", "popen", "exec", "execSync", "getoutput", "getstatusoutput", "shell" })) return true;
    // Python's `subprocess.run("ls -l", shell=True)` and Node's `spawnSync("ls -l")`: a
    // line, given as one `String`.
    var n: usize = 0;
    for (types) |t| n += @intFromBool(t == .string);
    return n == 1 and !std.mem.eql(u8, q, "exec");
}

/// Go's `exec.Command(name, args…)` and Rust's `Command::new(name)`, `s`: the command, made.
fn commandCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const message = try c.print("{s}: {s}", .{ try s.missing(c), what_run });
    const text = try commandText(c, s.args, a.texts, a.types, false) orelse {
        try c.report(s.missingAt(), "unknown-function", message, "write `process::Command.new(program, [arg, …])`, then `try command.run(process::Stdin.Empty, io)`");
        return true;
    };
    try c.reportEdit(s.missingAt(), "unknown-function", message, .{ .start = s.e.start, .end = s.e.end, .text = text, .import = "std::process", .note = ", then `try command.run(process::Stdin.Empty, io)`" });
    return true;
}

/// Whether `s` is written `T::name(…)` with `T` the last name of its qualifier, as Rust's
/// `Command::new(…)`, not `process::Command.new(…)`, a function of a type.
fn rustPath(c: *Checker, s: Shape, t: []const u8) bool {
    return std.mem.eql(u8, lastName(s.qualifier), t) and s.name_at >= 2 and std.mem.eql(u8, c.src.text[s.name_at - 2 .. s.name_at], "::");
}

/// Rust's `Command::new(name)`, `s`.
fn rustCommandCall(c: *Checker, s: Shape) habits.Error!bool {
    if (!rustPath(c, s, "Command")) return false;
    return commandCall(c, s);
}

/// Python's `subprocess.run([…])`, Node's `execSync(…)`, C's `system(…)`, `s`: the command
/// and its `run`.
fn runCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    const message = try c.print("{s}: {s}", .{ try s.missing(c), what_run });
    const command = try commandText(c, s.args, a.texts, a.types, shellCall(lastName(s.qualifier), s.name, s.args, a.types)) orelse {
        try c.report(s.missingAt(), "unknown-function", message, "write `process::Command.new(program, [arg, …]).run(process::Stdin.Empty, io)`");
        return true;
    };
    const text = try c.print("{s}.run(process::Stdin.Empty, {s})", .{ command, io orelse "io" });
    try c.reportFix(s.missingAt(), "unknown-function", message, try runFix(c, s.e, .{ .start = s.e.start, .end = s.e.end, .text = text, .import = "std::process", .io = io == null }, "run"));
    return true;
}

/// What function `name` of type `t` of `std::process` returns; `void` where the build
/// doesn't reach it (see `stdRet`).
fn attachedRet(c: *Checker, t: []const u8, name: []const u8) Type {
    const s = c.table.stdType(t) orelse return .void;
    const i = c.table.findAttached(s, name) orelse return .void;
    return c.table.sigAt(i).ret orelse .void;
}

/// The fix `edit`, in place of `e`, a call of function `name` of `std::process`, `run` for
/// `process::Command.run` and `signal` for `process::Child.signal`, which fails: with `try`
/// where it is the value of a `let`, as on a line of its own.
fn runFix(c: *Checker, e: *const ast.Expr, edit: Checker.Edit, name: []const u8) !Checker.Fix {
    const ret = if (std.mem.eql(u8, name, "run"))
        attachedRet(c, "process::Command", "run")
    else if (std.mem.eql(u8, name, "signal"))
        attachedRet(c, "process::Child", "signal")
    else
        c.stdRet("std::process", name);
    if (!ret.isUnion()) return c.callFix(edit, ret);
    var tried = edit;
    tried.text = try c.print("try {s}", .{edit.text});
    return try c.leadFix(e, tried, ret) orelse try c.callFix(edit, ret);
}

/// `exec.LookPath(name)`, `shutil.which(name)`, `s`: `process::find_program(name, io)`.
fn findCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    var name: ?[]const u8 = null;
    for (a.texts, a.types) |x, t| if (name == null and t == .string) {
        name = x;
    };
    const message = try c.print("{s}: a program is found as `run` would find it, on the `PATH`'s absolute entries, by `process::find_program(name, io)`, null where none has it", .{try s.missing(c)});
    const text = try c.print("process::find_program({s}, {s})", .{ name orelse "name", io orelse "io" });
    try c.reportFix(s.missingAt(), "unknown-function", message, try runFix(c, s.e, .{ .start = s.e.start, .end = s.e.end, .text = text, .import = "std::process", .io = io == null }, "find_program"));
    return true;
}

/// `os.Setenv(k, v)`, `env::set_var(k, v)`, `setenv(k, v, 1)`, `s`: this program's
/// environment never changes; a child's does, on its command.
fn setenvCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    var strings: std.ArrayList([]const u8) = .empty;
    // `put` takes them: a place is given with `own`.
    for (s.args, a.types) |x, t| if (t == .string) try strings.append(c.arena, try c.givenText(x, t));
    const clear = std.mem.indexOf(u8, s.name, "lear") != null;
    const remove = std.mem.indexOf(u8, s.name, "nset") != null or std.mem.indexOf(u8, s.name, "remove") != null;
    const put = if (clear)
        "command.env->clear()"
    else if (remove)
        try c.print("command.env->remove({s})", .{if (strings.items.len > 0) strings.items[0] else "name"})
    else if (strings.items.len >= 2)
        try c.print("command.env->put({s}, {s})", .{ strings.items[0], strings.items[1] })
    else
        "command.env->put(name, value)";
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), env_why }), try envFix(c, put));
    return true;
}

/// Why this program's environment has no setter, after an error's start.
const env_why = "this program's environment never changes, as its working directory doesn't: both are the world's, set by whoever started it, and a change would reach every task at a distance";

/// The fix of a change to this program's environment: `put`, the command's change.
fn envFix(c: *Checker, put: []const u8) ![]const u8 {
    return c.print("to give a program this one runs a variable, change its command's: `{s}`, on the `process::Command`; a test of this program fakes its own with `sim.set_env(name, value)`", .{put});
}

/// `os.environ[key] = value`, `process.env[key] = value`: `target`, assigned.
pub fn environHabit(c: *Checker, target: *const ast.Expr, key: []const u8, value: []const u8) !void {
    try c.report(target.start, "unknown-name", try c.print("there is no `{s}`: {s}", .{ c.source(target), env_why }), try envFix(c, try c.print("command.env->put({s}, {s})", .{ key, value })));
}

/// What `env::all` is, after an error's start.
const all_what = "the whole environment is `env::all(io)`, a `Map<String, String>` copied from it; one variable is `env::get(name, io)`";

/// `os.Environ()`, `std::env::vars()`, `s`: `env::all(io)`.
fn environCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), all_what }), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("env::all({s})", .{io orelse "io"}), .import = "std::env", .io = io == null });
    return true;
}

/// What `env::get` is, after an error's start.
const get_what = "one variable of this program's environment is `env::get(name, io)`, a `?String`, null where it isn't set";

/// Reports `e`, another language's read of the environment variable `name`, after an
/// error's start, `missing`, and before `why`: `env::get(name, io)`, `?? default` after it
/// where there is one. `io` is the capability as the code names it, where it does.
fn reportGet(c: *Checker, e: *const ast.Expr, at: u32, code: []const u8, missing: []const u8, why: []const u8, name: []const u8, default: ?[]const u8, io: ?[]const u8) !void {
    const get = try c.print("env::get({s}, {s})", .{ name, io orelse "io" });
    const text = if (default) |d| try c.print("{s} ?? {s}", .{ get, d }) else get;
    const literal = name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"';
    const which = if (literal) try c.print("`{s}`", .{name[1 .. name.len - 1]}) else "it";
    try c.reportEdit(at, code, try c.print("{s}: {s}{s}", .{ missing, get_what, why }), .{ .start = e.start, .end = e.end, .text = text, .note = if (default == null) try c.print(", a `?String`, null where {s} isn't set", .{which}) else "", .import = "std::env", .io = io == null });
}

/// `os.Getenv(k)`, `os.getenv(k, d)`, `os.environ.get(k, d)`, `getenv(k)`,
/// `std::env::var(k)`, `s`: `env::get(k, io)`, with `?? d` for a default; Go's `Getenv`
/// gives `""` where it isn't set.
fn getenvCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    var given: [2]?[]const u8 = .{ null, null };
    var types: [2]Type = .{ .err, .err };
    var n: usize = 0;
    for (a.texts, a.types) |x, t| if (c.table.list.capability(t) == null and n < 2) {
        given[n] = x;
        types[n] = t;
        n += 1;
    };
    const missing = try s.missing(c);
    const name = given[0] orelse {
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ missing, get_what }), "write `env::get(name, io)`, with `import std::env` at the top of the file");
        return true;
    };
    const go = std.mem.eql(u8, s.name, "Getenv");
    const default: ?[]const u8 = if (given[1] != null and types[1] == .string) given[1] else if (go) "\"\"" else null;
    try reportGet(c, s.e, s.missingAt(), "unknown-function", missing, if (go) "; Go's empty text there is `?? \"\"`" else "", name, default, io);
    return true;
}

/// Whether `e` is Python's `os.environ` or Node's `process.env`, where the name before the
/// `.` is no local, constant or function, nor a module of this program.
fn isEnviron(c: *Checker, e: *const ast.Expr) bool {
    const x = stripParens(e);
    if (x.kind != .field) return false;
    const f = x.kind.field;
    if (f.arrow != null or f.colons) return false;
    const q = habits.foreignRoot(c, f.object) orelse return false;
    return (std.mem.eql(u8, q, "os") and std.mem.eql(u8, f.name.text, "environ")) or (std.mem.eql(u8, q, "process") and std.mem.eql(u8, f.name.text, "env"));
}

/// Python's `os.environ[key]` and Node's `process.env[key]`, `e`, read: `env::get(key, io)`.
/// Returns whether it reported it.
pub fn environIndexHabit(c: *Checker, e: *const ast.Expr) !bool {
    const x = e.kind.index;
    if (!isEnviron(c, x.object)) return false;
    const a = try c.argsAlone(&.{x.index});
    try reportGet(c, e, e.start, "unknown-name", try c.print("there is no `{s}`", .{c.source(stripParens(x.object))}), "", a.texts[0], null, null);
    return true;
}

/// Node's `process.env.HOME`, `e`, read: `env::get("HOME", io)`. Returns whether it
/// reported it.
pub fn environFieldHabit(c: *Checker, e: *const ast.Expr) !bool {
    const f = e.kind.field;
    if (f.arrow != null or f.colons or !isEnviron(c, f.object)) return false;
    try reportGet(c, e, e.start, "unknown-name", try c.print("there is no `{s}`", .{c.source(stripParens(f.object))}), "", try c.print("\"{s}\"", .{f.name.text}), null, null);
    return true;
}

/// What `main`'s `args` is, after an error's start.
const args_what = "the command line is `main`'s parameter `args: []String`, the program's name first";

/// Reports Go's `os.Args`, Python's `sys.argv`, Rust's `std::env::args()` and, with `node`,
/// Node's `process.argv`, `e`, written `written`: `args`, where `main` takes it or can.
/// Node's has the runtime first, so it is said in words.
fn argsHabit(c: *Checker, e: *const ast.Expr, at: u32, code: []const u8, written: []const u8, node: bool) !void {
    const message = try c.print("there is no `{s}`: {s}{s}", .{ written, args_what, if (node) ", so Node's `process.argv[2]`, the first after the script's name, is `args[1]`" else "" });
    const main = if (c.sig) |s| s.is_main else false;
    const has = if (c.findLocal("args")) |i| c.table.list.isStrings(c.locals.items[i].type) else false;
    if (!node) {
        if (has) return c.reportEdit(at, code, message, .of(e, "args"));
        // `main` taking no `args`: it takes it, before the rest.
        if (main) if (c.header) |h| if (h.decl) |d| {
            const taken = for (d.params) |p| {
                if (std.mem.eql(u8, p.name.text, "args")) break true;
            } else false;
            if (!taken) {
                const param: Piece = if (d.params.len > 0) .{ .start = d.params[0].name.start, .end = d.params[0].name.start, .text = "args: []String, " } else .{ .start = h.io.start, .end = h.io.start, .text = "args: []String" };
                return c.reportEdit(at, code, message, .{ .start = e.start, .end = e.end, .text = "args", .also = try c.arena.dupe(Piece, &.{param}), .note = ", and take `args: []String` first on `main`" });
            }
        };
    }
    const fix = if (has)
        "read `args`, one place lower than Node's, as `args[1]` for `process.argv[2]`"
    else if (main)
        "read `args`, declaring it first on `main`, as in `fn main(args: []String, io: std::Io)`"
    else if (c.sig) |s|
        try c.print("take `args: []String` as a parameter of `{s}`, and pass it `main`'s, declared first on `main`, as in `fn main(args: []String, io: std::Io)`", .{try c.named(s)})
    else
        "a test has no command line: give the function it tests a parameter `args: []String`, and pass it the arguments to test";
    try c.report(at, code, message, fix);
}

/// Rust's `std::env::args()` and `process::args()`, `s`: `main`'s `args`.
fn argsCall(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |x| try c.argAlone(x);
    try argsHabit(c, s.e, s.missingAt(), "unknown-function", try s.what(c), false);
    return true;
}

/// Where what another language's module `name`, before a `.`, holds is here, as a message
/// and its fix; null for a name not among them.
pub fn receiverWhere(name: []const u8) ?[2][]const u8 {
    const env = "an environment variable is `env::get(name, io)`, of `std::env`; the command line is `main`'s parameter `args: []String`, the program's name first";
    if (std.mem.eql(u8, name, "os")) return .{ "what Go's and Python's `os` holds is in modules of `std`, each named by what it does", env ++ "; files and directories are `std::fs`'s, and running a program `std::process`'s; `kova doc files-and-os` shows each" };
    if (std.mem.eql(u8, name, "sys")) return .{ "what Python's `sys` holds is in `main`'s signature and modules of `std`", "the command line is `main`'s parameter `args: []String`, the program's name first; the exit status is what `main` returns; the standard streams are `stdout::print(text, io)`, `stderr::print(text, io)` and `fs::FileReader.stdin(io)`" };
    if (std.mem.eql(u8, name, "process")) return .{ "`std::process` is a module, which runs other programs, its names written after `::`, and what Node's `process` holds is elsewhere", env ++ "; this program's process id is `process::pid(io)`; the exit status is what `main` returns" };
    return null;
}

/// Why the parent's pid has no function.
const parent_why = "a pid this program didn't start may be reused under it, so the parent's has no function";

/// `os.Getpid()`, `getpid()`, `std::process::id()`, `s`: `process::pid(io)`; the parent's,
/// `getppid()`, in words.
fn pidCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    if (std.mem.indexOf(u8, s.name, "pp") != null or std.mem.indexOf(u8, s.name, "parent") != null) {
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), parent_why }), "give this program what it needs of its parent as an argument or an environment variable; this program's own is `process::pid(io)`");
        return true;
    }
    try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: this program's process id is `process::pid(io)`, a `u32`", .{try s.missing(c)}), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("process::pid({s})", .{io orelse "io"}), .import = "std::process", .io = io == null });
    return true;
}

/// What `process::executable` is, after an error's start.
const executable_what = "this program's own file, absolute, is `process::executable(io)`, which fails where the OS can't tell it";

/// `os.Executable()`, `std::env::current_exe()`, `s`: `process::executable(io)`.
fn executableCall(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const io = ioOf(c, a.texts, a.types);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), executable_what }), try runFix(c, s.e, .{ .start = s.e.start, .end = s.e.end, .text = try c.print("process::executable({s})", .{io orelse "io"}), .import = "std::process", .io = io == null }, "executable"));
    return true;
}

/// Python's `os.environ` and `sys.executable`, Node's `process.env`, `process.pid` and
/// `process.execPath`, `e`, read as values where the name before the `.` is no local,
/// constant or function, nor a module of this program. Returns whether it reported it.
pub fn selfFieldHabit(c: *Checker, e: *const ast.Expr) !bool {
    const f = e.kind.field;
    if (f.arrow != null or f.colons) return false;
    const object = stripParens(f.object);
    if (object.kind != .name) return false;
    if (c.file.lookup(object.kind.name)) |m| if (m >= c.file.modules.user) return false;
    const q = object.kind.name;
    const name = f.name.text;
    const message = try c.print("there is no `{s}.{s}`", .{ q, name });
    if ((std.mem.eql(u8, q, "os") and std.mem.eql(u8, name, "environ")) or (std.mem.eql(u8, q, "process") and std.mem.eql(u8, name, "env"))) {
        try c.reportEdit(e.start, "unknown-name", try c.print("{s}: {s}", .{ message, all_what }), .{ .start = e.start, .end = e.end, .text = "env::all(io)", .import = "std::env", .io = true });
        return true;
    }
    const go = std.mem.eql(u8, q, "os") and std.mem.eql(u8, name, "Args");
    const node = std.mem.eql(u8, q, "process") and std.mem.eql(u8, name, "argv");
    if (go or node or (std.mem.eql(u8, q, "sys") and std.mem.eql(u8, name, "argv"))) {
        try argsHabit(c, e, e.start, "unknown-name", c.source(e), node);
        return true;
    }
    if (std.mem.eql(u8, q, "process") and std.mem.eql(u8, name, "pid")) {
        try c.reportEdit(e.start, "unknown-name", try c.print("{s}: this program's process id is `process::pid(io)`, a `u32`", .{message}), .{ .start = e.start, .end = e.end, .text = "process::pid(io)", .import = "std::process", .io = true });
        return true;
    }
    if (std.mem.eql(u8, q, "process") and std.mem.eql(u8, name, "ppid")) {
        try c.report(e.start, "unknown-name", try c.print("{s}: {s}", .{ message, parent_why }), "give this program what it needs of its parent as an argument or an environment variable; this program's own is `process::pid(io)`");
        return true;
    }
    if ((std.mem.eql(u8, q, "sys") and std.mem.eql(u8, name, "executable")) or (std.mem.eql(u8, q, "process") and std.mem.eql(u8, name, "execPath"))) {
        try c.reportFix(e.start, "unknown-name", try c.print("{s}: {s}", .{ message, executable_what }), try runFix(c, e, .{ .start = e.start, .end = e.end, .text = "process::executable(io)", .import = "std::process", .io = true }, "executable"));
        return true;
    }
    return false;
}

/// Rust's `Stdio::inherit()`, `Stdio::null()` and `Stdio::piped()`, `s`, which stand for any
/// of a child's three streams.
fn stdioCall(c: *Checker, s: Shape) habits.Error!bool {
    if (!rustPath(c, s, "Stdio")) return false;
    const why = try streamWhy(c, null, s.name) orelse return false;
    for (s.args) |x| try c.argAlone(x);
    try c.report(s.at, "unknown-function", try c.print("there is no `{s}`: {s}", .{ try s.what(c), why[0] }), why[1]);
    return true;
}

/// Why another language's stream word, `name`, as `Stdio::inherit()`'s or `Stdin.Inherit`'s,
/// isn't one here, and the fix, for the stream `which` names, `Stdin`, `Stdout` or
/// `Stderr`, or null for any of the three; null for another word.
fn streamWhy(c: *Checker, which: ?[]const u8, name: []const u8) !?[2][]const u8 {
    const as_given = ", for the stream it stands for";
    if (isOneOf(name, &.{ "inherit", "Inherit", "Inherited" })) {
        const why = "this program's own stream is a file, as everywhere, so a child given the user's terminal gets that file";
        const w = which orelse return .{ why, "write `process::Stdin.File{ file: fs::FileReader.stdin(io) }`, `process::Stdout.File{ file: fs::FileWriter.stdout(io) }` or `process::Stderr.File{ file: fs::FileWriter.stderr(io) }`" ++ as_given };
        if (std.mem.eql(u8, w, "Stdin")) return .{ why, "write `process::Stdin.File{ file: fs::FileReader.stdin(io) }`" };
        return .{ why, try c.print("write `process::{s}.File{{ file: fs::FileWriter.{s}(io) }}`", .{ w, streamField(w) }) };
    }
    if (isOneOf(name, &.{ "null", "Null", "DevNull", "devnull", "Discard", "None", "Empty" })) {
        const w = which orelse return .{ "the null device is `process::Stdin.Empty` for a child's standard input, with nothing to read, and `process::Stdout.Discard` or `process::Stderr.Discard` for an output dropped", "write `process::Stdin.Empty`, `process::Stdout.Discard` or `process::Stderr.Discard`" ++ as_given };
        if (std.mem.eql(u8, w, "Stdin")) return .{ "a child's standard input with nothing to read is `process::Stdin.Empty`, the null device", "write `process::Stdin.Empty`" };
        return .{ try c.print("a child's standard {s} that is dropped is `process::{s}.Discard`, the null device", .{ streamWords(w), w }), try c.print("write `process::{s}.Discard`", .{w}) };
    }
    if (isOneOf(name, &.{ "piped", "Piped", "Pipe", "PIPE" })) {
        const out_pipe = "a pipe is two files, `process::Pipe.open(io)`, whose ends move apart: one given to a child, the other used here; `run` keeps a child's standard output and error itself";
        const pipe = out_pipe ++ ", and takes its standard input whole, as bytes";
        const w = which orelse return .{ pipe, "write `let pipe = try process::Pipe.open(io)`, give `process::Child.open` `process::Stdin.File{ file: pipe.reader }`, `process::Stdout.File{ file: pipe.writer }` or `process::Stderr.File{ file: pipe.writer }`, and use the other end here; or `try command.run(process::Stdin.Bytes{ bytes: text }, io)`, then `out.stdout` and `out.stderr`" };
        if (std.mem.eql(u8, w, "Stdin")) return .{ pipe, "write `process::Stdin.Bytes{ bytes: text }` for its input, and read `out.stdout` from `try command.run(stdin, io)`; to write while it runs, `let pipe = try process::Pipe.open(io)`, give `process::Child.open` `process::Stdin.File{ file: pipe.reader }`, and write `pipe.writer`" };
        return .{ out_pipe, try c.print("write `let pipe = try process::Pipe.open(io)`, give `process::Child.open` `process::{s}.File{{ file: pipe.writer }}`, and read `pipe.reader`; or `try command.run(stdin, io)`, then `out.{s}`", .{ w, streamField(w) }) };
    }
    return null;
}

/// `stdout` or `stderr`, for the stream `which`, `Stdout` or `Stderr`: `fs::FileWriter`'s
/// function, `process::Output`'s field.
fn streamField(which: []const u8) []const u8 {
    return if (std.mem.eql(u8, which, "Stdout")) "stdout" else "stderr";
}

/// `output` or `error`, for the stream `which`, `Stdout` or `Stderr`, after "standard".
fn streamWords(which: []const u8) []const u8 {
    return if (std.mem.eql(u8, which, "Stdout")) "output" else "error";
}

/// `process::Stdin.Inherit`, `process::Stdout.Piped`, `Null`: a variant a stream of
/// `std::process` lacks, `name`. Returns whether it reported it.
pub fn stdinVariantHabit(c: *Checker, info: anytype, name: ast.Name) !bool {
    if (!info.src.in_std) return false;
    const which = for ([_][]const u8{ "Stdin", "Stdout", "Stderr" }) |w| {
        if (std.mem.startsWith(u8, info.name, "process::") and std.mem.eql(u8, info.name["process::".len..], w)) break w;
    } else return false;
    const why = try streamWhy(c, which, name.text) orelse return false;
    try c.report(name.start, "unknown-variant", try c.print("`process::{s}` has no variant `{s}`: {s}", .{ which, name.text, why[0] }), why[1]);
    return true;
}

/// Another language's verb on a command, `m`: Go's `cmd.Output()` and `cmd.Run()`, Rust's
/// `cmd.output()` and `cmd.status()`, `CombinedOutput` (`run`); Rust's builder,
/// `cmd.arg(x)`, `cmd.env(k, v)`, `cmd.current_dir(d)` (the fields).
fn commandMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    if (m.on_type or !info.src.in_std or !std.mem.eql(u8, info.name, "process::Command")) return false;
    const name = m.name.text;
    const x = c.source(stripParens(m.object));
    const a = try c.argsAlone(m.args);
    const io = ioOf(c, a.texts, a.types);
    if (isOneOf(name, &.{ "output", "Output", "status", "Run", "CombinedOutput", "combined_output", "exec", "execute", "communicate", "wait", "Wait", "check_output", "call", "run_output" })) {
        const combined = std.mem.eql(u8, name, "CombinedOutput") or std.mem.eql(u8, name, "combined_output");
        const message = try c.print("`process::Command` has no function `{s}`: `{s}.run(stdin, io)` starts it and waits for its end, and its result holds how it ended and all it wrote{s}", .{ name, x, if (combined) ", its standard output and error apart, `out.stdout` and `out.stderr`; both as one stream, in order, is `process::Stderr.Stdout`, given to `process::Child.open`" else "" });
        const text = try c.print("{s}.run(process::Stdin.Empty, {s})", .{ x, io orelse "io" });
        try c.reportFix(m.name.start, "unknown-function", message, try runFix(c, m.e, .{ .start = m.e.start, .end = m.e.end, .text = text, .io = io == null, .import = "std::process" }, "run"));
        return true;
    }
    const field: ?[]const u8 = if (isOneOf(name, &.{ "arg", "Arg" }) and a.texts.len == 1)
        try c.print("{s}.args->push({s})", .{ x, try c.givenText(m.args[0], a.types[0]) })
    else if (std.mem.eql(u8, name, "env") and a.texts.len == 2)
        try c.print("{s}.env->put({s}, {s})", .{ x, try c.givenText(m.args[0], a.types[0]), try c.givenText(m.args[1], a.types[1]) })
    else if (isOneOf(name, &.{ "env_remove", "unsetenv" }) and a.texts.len == 1)
        try c.print("{s}.env->remove({s})", .{ x, a.texts[0] })
    else if (isOneOf(name, &.{ "env_clear", "clearenv" }) and a.texts.len == 0)
        try c.print("{s}.env->clear()", .{x})
    else if (isOneOf(name, &.{ "current_dir", "Dir", "dir", "chdir", "cwd" }) and a.texts.len == 1)
        try c.print("{s}.cwd = {s}", .{ x, a.texts[0] })
    else
        null;
    const written = field orelse return false;
    try c.reportEdit(m.name.start, "unknown-function", try c.print("`process::Command` has no function `{s}`: a command is plain data, whose public fields `program`, `args`, `env`, `cwd` and `own_group` are set as any", .{name}), .{ .start = m.e.start, .end = m.e.end, .text = written });
    return true;
}

/// Another language's verb on a running child, `m`, on a `process::Child`: Rust's
/// `child.kill()` and Go's `Kill()`, Python's `terminate()` and `send_signal(s)`
/// (`child.signal(s, io)`, the one way to send a signal); Rust's `try_wait()` and Python's
/// `poll()` (`child->wait(io.within(0s))`); Rust's `id()` (`child.pid()`).
fn childMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    if (m.on_type or !info.src.in_std or !std.mem.eql(u8, info.name, "process::Child")) return false;
    const name = m.name.text;
    const x = c.source(stripParens(m.object));
    const a = try c.argsAlone(m.args);
    const io = ioOf(c, a.texts, a.types);
    const signal: ?[]const u8 = if (isOneOf(name, &.{ "kill", "Kill", "kill_now" }) and m.args.len == 0)
        "Kill"
    else if (isOneOf(name, &.{ "terminate", "Terminate" }) and m.args.len == 0)
        "Terminate"
    else
        null;
    if (signal) |sig| {
        const message = try c.print("`process::Child` has no function `{s}`: `{s}.signal(s, io)` is the one way to send a signal, and `std::Signal.{s}` is a signal", .{ name, x, sig });
        const text = try c.print("{s}.signal(std::Signal.{s}, {s})", .{ x, sig, io orelse "io" });
        try c.reportFix(m.name.start, "unknown-function", message, try runFix(c, m.e, .{ .start = m.e.start, .end = m.e.end, .text = text, .io = io == null, .import = "std" }, "signal"));
        return true;
    }
    if (isOneOf(name, &.{ "kill", "Kill", "send_signal", "sendSignal", "Signal" })) {
        try c.report(m.name.start, "unknown-function", try c.print("`process::Child` has no function `{s}`: `{s}.signal(s, io)` is the one way to send a signal, `s` a `std::Signal`", .{ name, x }), try c.print("write `try {s}.signal(std::Signal.Terminate, io)`, with the signal meant, as `std::Signal.Kill` or `std::Signal.Interrupt`", .{x}));
        return true;
    }
    if (isOneOf(name, &.{ "try_wait", "poll", "TryWait" }) and m.args.len == 0) {
        try c.reportEdit(m.name.start, "unknown-function", try c.print("`process::Child` has no function `{s}`: a wait through `io.within(0s)` asks once whether it has ended, failing with `std::IoError.TimedOut` while it runs", .{name}), .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}->wait({s}.within(0s))", .{ x, io orelse "io" }), .io = io == null });
        return true;
    }
    if (isOneOf(name, &.{ "id", "Pid", "getpid" }) and m.args.len == 0) {
        try c.reportEdit(m.name.start, "unknown-function", try c.print("`process::Child` has no function `{s}`: its process id is `{s}.pid()`", .{ name, x }), .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s}.pid()", .{x}) });
        return true;
    }
    return false;
}

/// A success or a code read as a flag or a number, `m`: `out.success()`,
/// `out.exit.ExitCode()`, on a `process::Output` or a `process::Exit`.
fn exitMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.typeAt(m.s).*;
    if (m.on_type or !info.src.in_std) return false;
    const output = std.mem.eql(u8, info.name, "process::Output");
    if (!output and !std.mem.eql(u8, info.name, "process::Exit")) return false;
    _ = try c.argsAlone(m.args);
    const x = c.source(stripParens(m.object));
    return exitHabit(c, m.name, if (output) try c.print("{s}.exit", .{x}) else x, .{ m.e.start, m.e.end }, info.name, false);
}

/// `out.returncode`, `out.success`, `out.exit.code`: a field another language's result has,
/// `name` of `object`, of type `s`. Returns whether it reported it.
pub fn processFieldHabit(c: *Checker, s: u32, object: *const ast.Expr, name: ast.Name) !bool {
    const info = c.table.typeAt(s).*;
    if (!info.src.in_std or info.field(name.text) != null) return false;
    const x = c.source(stripParens(object));
    const span: [2]u32 = .{ object.start, name.start + @as(u32, @intCast(name.text.len)) };
    if (std.mem.eql(u8, info.name, "process::Output")) return exitHabit(c, name, try c.print("{s}.exit", .{x}), span, info.name, true);
    if (std.mem.eql(u8, info.name, "process::Exit")) return exitHabit(c, name, x, span, info.name, true);
    return false;
}

/// Reports `name`, a success or a code read from `exit`, a `process::Exit`'s text, in the
/// text at `span`, on a value of type `type_name`, as a field where `field` is true, else a
/// function: a success is compared, a code matched. False for another name.
fn exitHabit(c: *Checker, name: ast.Name, exit: []const u8, span: [2]u32, type_name: []const u8, field: bool) !bool {
    const success = isOneOf(name.text, &.{ "success", "Success", "ok", "is_ok", "is_success", "succeeded", "Successful", "successful" });
    const code = isOneOf(name.text, &.{ "code", "ExitCode", "exit_code", "returncode", "status", "exitCode", "exit_status", "ExitStatus" });
    if (!success and !code) return false;
    const what = "how a child ended is data, an `Exit`, `Exited{ code }` or `Killed{ signal }`, and whether it failed is the program's to say, on the line that compares it";
    const code_name = if (field) "unknown-field" else "unknown-function";
    const kind = if (field) "field" else "function";
    if (success) {
        try c.reportEdit(name.start, code_name, try c.print("`{s}` has no {s} `{s}`: {s}", .{ type_name, kind, name.text, what }), .{ .start = span[0], .end = span[1], .text = try c.print("{s} == process::Exit.Exited{{ code: 0 }}", .{exit}), .import = "std::process" });
        return true;
    }
    try c.report(name.start, code_name, try c.print("`{s}` has no {s} `{s}`: {s}, a signal's end having no code", .{ type_name, kind, name.text, what }), try c.print("compare it, `{s} == process::Exit.Exited{{ code: 1 }}`, or match it: `match {s} {{ process::Exit.Exited{{ code: code }} => … process::Exit.Killed{{ signal: signal }} => … }}`", .{ exit, exit }));
    return true;
}

/// Whether `e`, a `try` before it or none, opens the null device by its path:
/// `fs::FileReader.open("/dev/null", io)`, `fs::FileWriter.open("/dev/null", …, io)`.
fn opensNull(e: *const ast.Expr) bool {
    var v = stripParens(e);
    if (v.kind == .@"try") v = stripParens(v.kind.@"try");
    if (v.kind != .method_call or !std.mem.eql(u8, v.kind.method_call.name.text, "open") or v.kind.method_call.args.len == 0) return false;
    const path = stripParens(v.kind.method_call.args[0]);
    return path.kind == .string and std.mem.eql(u8, path.kind.string, "/dev/null");
}

/// The variant that is the null device of the stream `x` gives, a `process::Stdin.File{ file: f }`,
/// `Stdout.File` or `Stderr.File` whose file `f` is the null device opened by its path, there
/// or in the `let` of a local; else null. The local, where `f` is one.
fn nullStream(c: *Checker, x: *const ast.Expr) ?struct { variant: []const u8, local: ?usize } {
    const arg = stripParens(x);
    if (arg.kind != .struct_lit) return null;
    const lit = arg.kind.struct_lit;
    const variant = lit.variant orelse return null;
    if (!std.mem.eql(u8, variant.text, "File") or lit.fields.len != 1) return null;
    const empty: []const u8 = if (std.mem.endsWith(u8, lit.type_name.text, "Stdin"))
        "process::Stdin.Empty"
    else if (std.mem.endsWith(u8, lit.type_name.text, "Stdout"))
        "process::Stdout.Discard"
    else if (std.mem.endsWith(u8, lit.type_name.text, "Stderr"))
        "process::Stderr.Discard"
    else
        return null;
    const file = stripParens(lit.fields[0].value);
    if (file.kind == .name) {
        const i = c.findLocal(file.kind.name) orelse return null;
        const bound = c.locals.items[i].bound orelse return null;
        const value = bound.decl.value orelse return null;
        if (!opensNull(value)) return null;
        return .{ .variant = empty, .local = i };
    }
    if (!opensNull(file)) return null;
    return .{ .variant = empty, .local = null };
}

/// `command.run(process::Stdin.File{ file: null_device }, io)` and `process::Child.open(…)`'s
/// three streams, `a`: a stream whose file is the null device opened by its path, there or in
/// the `let` of a local, which `process::Stdin.Empty`, `Stdout.Discard` and `Stderr.Discard`
/// are, opening no file. The `let` goes with the fix.
fn nullDevice(c: *Checker, a: habits.Args) habits.Error!bool {
    var any = false;
    for (a.args) |x| any = any or nullStream(c, x) != null;
    if (!any) return false;
    for (a.args) |x| {
        const found = nullStream(c, x) orelse {
            try c.argAlone(x);
            continue;
        };
        const arg = stripParens(x);
        var gone: []const Piece = &.{};
        if (found.local) |i| {
            const local = &c.locals.items[i];
            const bound = local.bound.?;
            // Its line, removed, where nothing read it before: the move here is its last read.
            if (local.reads == 0) {
                const text = c.src.text;
                var start = bound.decl.start;
                while (start > 0 and (text[start - 1] == ' ' or text[start - 1] == '\t')) start -= 1;
                var end = local.decl_end;
                if (end < text.len and text[end] == '\n') end += 1;
                gone = try c.arena.dupe(Piece, &.{.{ .start = start, .end = end, .text = "" }});
            }
            local.reads += 1;
            local.moves += 1;
        }
        const message = if (std.mem.eql(u8, found.variant, "process::Stdin.Empty"))
            "a child's standard input that is the null device, with nothing to read, is `process::Stdin.Empty`, which opens no file here"
        else
            try c.print("a child's standard {s} that is the null device, dropping what it writes, is `{s}`, which opens no file here", .{ if (std.mem.eql(u8, found.variant, "process::Stdout.Discard")) "output" else "error", found.variant });
        try c.reportEdit(arg.start, "null-device", message, .{ .start = arg.start, .end = arg.end, .text = found.variant, .also = gone, .note = if (gone.len > 0) ", and remove the `let` that opens the null device" else "" });
    }
    return true;
}
