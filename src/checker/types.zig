//! Types: the store, `TypeInfo` and `Types` (instances, lists, maps, capabilities), and the names
//! of `std`'s types the compiler knows.
//!
//! `std`'s own source is checked with every module, as files of it (see `diag.Source.in_std`):
//! its types are named `List`, and only it may call the lowest layer of `std::ptr` (see
//! `ptrCall`), or see a field of its types. A type of any module that
//! implements `std::Cleanup` is dropped and cloned by its own functions (see `TypeInfo.drops`). `xs[i]` and
//! `for x in xs` on a `List` reach its items through the fields `items` and `count`
//! (see `Types.listOf`); a `Map` and a `Set` are Kova's alone, named by their functions as any
//! type is. `std::Io` and `std::Cpu` are concrete capabilities implementing the sealed
//! `std::Capability` interface. Only a parameter or a local holds one, whole; a capability
//! parameter follows the ordinary parameters (`Types.capability`). Only the public methods
//! can be called outside `std` (`Capability.publicMethod`). Start-up passes `main` its
//! `args` and real `io` as declared (`checkMain`); `io.cpu()` derives a `Cpu`. The test
//! runner provides either a real `io` or a `testing::World` as declared (`testParam`).
//! Each other directory of `std`'s source is a module, as `std::testing`, whose functions a
//! call names after its last name, `testing::expect`, and checks as any call (see
//! `Modules`): the compiler knows none of them.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const arena_backing = @import("../arena_backing.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const type_job = @import("type_job.zig");
const Header = @import("../checked.zig").Header;
const report = @import("../checker.zig").report;
const isPlainIn = @import("helpers.zig").isPlainIn;
const heldOf = @import("helpers.zig").heldOf;
const isOneOf = @import("helpers.zig").isOneOf;
const holdsPointer = @import("helpers.zig").holdsPointer;
const TypePath = @import("helpers.zig").TypePath;
const Visited = @import("helpers.zig").Visited;
const pointerParam = @import("helpers.zig").pointerParam;
const StdIface = @import("interfaces.zig").StdIface;
const numeric = @import("numeric.zig");
const stdUnmetFix = @import("interfaces.zig").stdUnmetFix;
const FileScope = @import("tables.zig").FileScope;
const FuncShape = @import("tables.zig").FuncShape;
const Iface = @import("tables.zig").Iface;
const Record = @import("tables.zig").Record;
const Signature = @import("tables.zig").Signature;
const UsedUp = @import("tables.zig").UsedUp;
const modeWord = @import("tables.zig").modeWord;
const isBuiltinName = @import("written_types.zig").isBuiltinName;
const ownName = @import("written_types.zig").ownName;
const spelledIn = @import("written_types.zig").spelledIn;

/// A struct or an enum of the module. An enum has variants and no fields of its own; a
/// struct has fields and no variants.
/// A name-table entry only. Resolution returns the target, never a Type for the alias.
pub const Alias = struct {
    written: ast.Name,
    state: enum { unresolved, resolving, resolved } = .unresolved,
    target: Type = .err,
};

/// An interface a condition names, or that one is on: a module's, or one of `std` the
/// compiler knows (`std::Equality`, `std::Order`, `std::Hash`).
pub const Target = union(enum) {
    iface: u32,
    std: StdIface,

    pub fn eql(a: Target, b: Target) bool {
        return std.meta.eql(a, b);
    }
};

/// One interface of a condition on a type's line, `T: A` of `implements I if T: A & B`.
pub const Condition = struct {
    on: Target,
    /// The type parameter, by its place in the declaration's.
    parameter: u32,
    bound: Target,
    /// Where `bound` is written, and the part of the line it is in (`ast.Condition`).
    at: u32,
    part: *const ast.Condition,
};

pub const TypeInfo = struct {
    /// As another module's file writes it (see `declaredName`); a message names the type as
    /// its own file writes it (see `namedIn`).
    name: []const u8,
    /// The original short name, not a display name with a module or arguments.
    declared_name: ?[]const u8 = null,
    src: *const diag.Source,
    /// Written `pub`: other modules see it. An instance is as visible as its declaration.
    public: bool = false,
    /// Written `export struct`: it has C's layout and crosses to C by value.
    exported: bool = false,
    /// A struct or union of a package's `c.h`, whose fields are those a body reaches; one
    /// that isn't built is known only behind a raw pointer, `?Ptr<c::FILE>` (see
    /// `checker/c_structs.zig`).
    c_record: ?*const C.CRecord = null,
    identity_header: ?struct { package: []const u8, name: []const u8, table: *const @import("../c_header_table.zig").Table } = null,
    alias: ?*Alias = null,
    name_start: u32,
    /// Of a declared struct, enum or interface, the offset of its keyword, where `pub` goes.
    decl_start: u32 = 0,
    line: u32,
    in_test_file: bool,
    fields: []Field,
    /// The variants of an enum, in the order they are declared; null for a struct.
    variants: ?[]Variant = null,
    /// It declares `implements std::Error`, so it can be the `E` of `T!E`.
    is_error: bool = false,
    /// A type parameter, of a generic struct, enum or function: it has no fields and no
    /// functions, and a body can move or drop a value of it, and use what its constraints grant.
    param: bool = false,
    /// For a generic struct or enum, and each instance of it, the declaration's index.
    /// The declaration is its own instance, whose type arguments are its type parameters.
    generic: ?u32 = null,
    /// The type arguments of an instance, as `u32` of `Box<u32>`.
    args: []const Type = &.{},
    /// It holds a type parameter, in itself or in its type arguments: a type only a
    /// generic body or declaration names, which is never compiled.
    open: bool = false,
    /// An instance made before the fields of its declaration were read: its own are made
    /// once they are (see `Types.ready`).
    pending: bool = false,
    /// Its fields, and its variants', are given for good: those of a declaration once every
    /// declaration's are read, an instance's once `fill` gives them, a C struct's once
    /// `recordType` does (the fields its field macros add later hold nothing new). Never so
    /// for a type parameter, whose constraints are read later. Only then is `held` kept.
    settled: bool = false,
    /// What is worked out from the fields of each type it holds in place (see
    /// `helpers.heldOf`): `walking` while it is.
    held: union(enum) { unknown, walking, known: @import("helpers.zig").Held } = .unknown,
    /// What keeps a value of it on its thread, once worked out (see `Types.threadBound`).
    thread: union(enum) { unknown, known: ?Types.ThreadBound } = .unknown,
    /// An interface: a value of it is a borrow of any value that implements it, which a
    /// parameter holds and nothing else.
    iface: ?*Iface = null,
    /// Of a type parameter, the interfaces that constrain it, by index, those its
    /// function inherits from the generic type it is attached to first.
    constraints: []const u32 = &.{},
    /// Of a type parameter of a function attached to a generic type, how many of
    /// `constraints`, first, are the type's own: a clash among them is reported there.
    inherited_constraints: u32 = 0,
    /// Of a type parameter, a constraint written after it had its error, as a bare `Hash`:
    /// what it was meant to grant is unknown, so no later error says it has none.
    constraint_error: bool = false,
    /// Of a struct or an enum, the interfaces its declaration names after `implements`, by
    /// index, and where each is written.
    implements: []const u32 = &.{},
    implements_at: []const ast.Path = &.{},
    written_implements: []const ast.Path = &.{},
    written_conditions: []const ast.Condition = &.{},
    /// Of a type parameter, the interfaces of `std` that constrain it, besides `std::Error`;
    /// of a struct or an enum, those its declaration names after `implements`, whose
    /// function it writes for itself.
    std_ifaces: std.EnumSet(StdIface) = .empty,
    /// Of a type parameter, the numeric constraints of `std` on it (`checker/numeric.zig`):
    /// only the built-in numbers meet one, so a value of it is plain data, and each one
    /// puts what it extends in `std_ifaces`.
    numeric: numeric.Set = .empty,
    /// Of a type parameter of a function of `std::simd`, its constraint, which only `std`
    /// names and only the vectors meet (`checker/vectors.zig`): a value of it is plain data.
    lanes: ?@import("vectors.zig").Lanes = null,
    /// Of a struct or an enum, where it names each of `std_ifaces`.
    std_at: std.EnumArray(StdIface, u32) = .initFill(0),
    /// A raw pointer, `Ptr<T>`: an instance of a generic
    /// declaration of the compiler's, whose one type argument is what it points to. It is
    /// a primitive, with no fields.
    pointer: bool = false,
    /// A function type, as `fn(u32, mut T) bool`: an instance of a generic declaration of
    /// the compiler's, one for each shape, the modes of the parameters and whether it
    /// returns a value. Its type arguments are the types of the parameters, then the
    /// return type, so a type parameter in it is replaced as in any instance. It is a
    /// primitive, copied without a word, with no fields.
    func: ?FuncShape = null,
    /// An array, `[N]T`: `N`, its length. An instance of a generic declaration of the
    /// compiler's, one for each length, whose one type argument is the type of the items,
    /// and whose one field, `items`, is of that type: the C holds `N` of it (see
    /// `Types.array`).
    array: ?u64 = null,
    /// Index in `Mono.made` of the function instance that introduced this
    /// type. Its implicit operations continue that specialization path.
    made_by: ?u32 = null,
    /// Where a type the source writes first names it (`written`), else the statement or
    /// expression it was first made for: where `type-too-big` reports a type no declaration
    /// places, an instance, an array or a C struct (`checker/type_sizes.zig`).
    seen: ?Seen = null,
    /// It implements `std::Cleanup`: dropping it calls its own `cleanup`, then drops its fields,
    /// no field moves out of it, and it is not plain data, whatever its fields.
    drops: bool = false,
    /// Of a struct of `std`, its mark `#used_up(…)`: a local of it is used up on every path
    /// that leaves its scope but by an error (`unfinished-writer`).
    used_up: ?*const UsedUp = null,
    /// Of a struct or an enum the compiler writes `serialize` or `deserialize` for, which
    /// and from what (`checker/wire.zig`).
    wire: ?*const @import("wire.zig").Wire = null,
    /// Of a struct or an enum of the program, every mark the compiler writes its functions
    /// from is there: a `#key` after each field, a `#value` after each variant's name, and
    /// above an enum with fields its tag's `#key` (`wire.marksOf`).
    marks_whole: bool = false,
    /// Of a struct or an enum that implements `std::Equality` or `std::Hash`, whether it
    /// writes `==` or `hash` itself; else the compiler writes it from the fields.
    own_eq: bool = false,
    own_hash: bool = false,
    /// Of a generic struct or enum, the conditions its line writes after `if`: it implements
    /// `on` for the instances whose type argument `parameter` implements `bound`, for each
    /// condition on `on` (design/generics.md, Interfaces and generics). An interface with none it implements for
    /// every instance. Read with the type parameters, before any type is checked against
    /// an interface.
    conditions: []const Condition = &.{},
    /// The interfaces whose condition had an error: what it says is not known.
    condition_errors: []const Target = &.{},

    pub const Seen = struct { src: *const diag.Source, at: u32, written: bool };

    /// Shared by the declaration and its instances, checked once in its file.
    pub const FieldDefault = struct {
        expr: *const ast.Expr,
        file: *const @import("tables.zig").FileScope,
        scope: []const @import("tables.zig").Scoped,
        value: ?*C.Expr = null,
        checking: bool = false,
        /// The value's type or an operation in it still mentions a type parameter.
        specialize: bool = false,
    };

    pub const Field = struct {
        name: []const u8,
        start: u32,
        type: Type,
        default: ?*FieldDefault = null,
        /// Written `pub`, on a struct's field: other modules see it where they see the
        /// struct. A variant's field is as visible as its enum.
        public: bool = false,
        /// Written `indirect`: its value is held elsewhere, on the heap, so the type that
        /// holds it is not plain data, and can hold itself through it.
        indirect: bool = false,
        /// Its type as written, where it is a `c::` name, which a library's header can't
        /// show (`c-in-export`).
        c_name: ?ast.Name = null,
        /// Its type as written, where it names a `c::` type anywhere, as `?c::pthread_t` or
        /// `List<c::struct_stat>`: its holder is an owner on every target
        /// (see `helpers.cOwner`).
        c_written: ?[]const u8 = null,
        /// Of a C struct's field: where it is in it (`checker/c_structs.zig`).
        c: ?*const @import("c_structs.zig").CField = null,

        /// The layout edge of an inline field. An optional still holds its item in place.
        pub fn inPlaceIndex(f: Field) ?u32 {
            return if (f.indirect) null else f.type.base().namedIndex();
        }
    };

    /// A variant, whose fields are declared as a struct's are.
    /// A message names it with its enum's name, as `Shape.Circle` (see `variantRecord`).
    pub const Variant = struct {
        name: ast.Name,
        fields: []Field = &.{},
        /// See `ast.Variant.tuple`.
        tuple: bool = false,
    };

    pub fn field(s: TypeInfo, name: []const u8) ?u32 {
        return s.record().field(name);
    }

    /// Whether `indirect` can hold this nonoptional payload: a record with a layout.
    pub fn canHoldIndirect(t: *const TypeInfo) bool {
        if (t.c_record) |r| return r.unbuilt == null and r.function == null;
        return t.array == null and !t.param and !t.pointer and t.func == null and t.iface == null and t.alias == null;
    }

    /// The fields of a struct.
    pub fn record(s: TypeInfo) Record {
        return .{ .of = s, .fields = s.fields };
    }

    /// The fields of variant `v` of an enum.
    pub fn variantRecord(s: TypeInfo, v: u32) Record {
        return .{ .of = s, .variant = v, .fields = s.variants.?[v].fields };
    }

    /// The index of variant `name` of an enum; null for one it doesn't have, or a struct.
    pub fn variant(s: TypeInfo, name: []const u8) ?u32 {
        for (s.variants orelse return null, 0..) |v, i| {
            if (std.mem.eql(u8, v.name.text, name)) return @intCast(i);
        }
        return null;
    }

    pub fn isEnum(s: TypeInfo) bool {
        return s.variants != null;
    }

    /// Whether type `i`, this one, is declared as written: a struct or an enum, not a
    /// type parameter or an instance of a generic type made from its declaration.
    pub fn isDecl(s: TypeInfo, i: u32) bool {
        return !s.param and (s.generic == null or s.generic.? == i);
    }

    /// The declaration of type `i`, this one: its generic struct or enum for an instance.
    pub fn decl(s: TypeInfo, i: u32) u32 {
        return s.generic orelse i;
    }

    fn declName(s: *const TypeInfo, ts: *const Types, i: u32) []const u8 {
        const d = s.decl(i);
        return if (d == i) s.name else ts.typeAt(d).name;
    }

    fn capability(s: *const TypeInfo) ?Capability {
        if (s.param or !s.src.in_std) return null;
        return Capability.named(s.name);
    }

    /// `a struct`, `an enum` or `an interface`, for a message.
    pub fn kind(s: TypeInfo) []const u8 {
        return if (s.alias != null) "a type alias" else if (s.iface != null) "an interface" else if (s.isEnum()) "an enum" else "a struct";
    }

    /// The first variant of an enum that has a field `name`, and that field.
    pub fn variantWithField(s: TypeInfo, name: []const u8) ?struct { variant: u32, field: u32 } {
        for (s.variants orelse return null, 0..) |_, v| {
            if (s.variantRecord(@intCast(v)).field(name)) |k| return .{ .variant = @intCast(v), .field = k };
        }
        return null;
    }
};

/// A diagnostic type name, separate from the spelling used in edits and examples.
pub const TypeText = struct {
    resolved: []const u8,
    written: ?[]const u8 = null,
    article: bool = false,

    pub fn withArticle(t: TypeText) TypeText {
        var text = t;
        text.article = true;
        return text;
    }

    pub fn format(t: TypeText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const name = t.written orelse t.resolved;
        if (t.article) try w.print("{f}", .{diag.an(name)}) else try w.print("`{s}`", .{name});
        if (!std.mem.eql(u8, name, t.resolved)) try w.print(" (`{s}`)", .{t.resolved});
    }
};

test "a diagnostic gives the alias first and prints an identical name only once" {
    var buf: [80]u8 = undefined;
    const same: TypeText = .{ .written = "Index", .resolved = "Index" };
    try std.testing.expectEqualStrings("an `Index`", try std.fmt.bufPrint(&buf, "{f}", .{same.withArticle()}));
    const queue: TypeText = .{ .written = "Queue", .resolved = "std::Owned" };
    try std.testing.expectEqualStrings("a `Queue` (`std::Owned`)", try std.fmt.bufPrint(&buf, "{f}", .{queue.withArticle()}));
}

pub const TypeSite = struct { src: *const diag.Source, start: u32 };

pub const AliasSpelling = struct {
    text: []const u8,
    /// The declaration index when the whole type is the alias, not a type containing it.
    declaration: ?u32,
    /// A compound spelling can be inserted only with the same bindings.
    references: []const Reference = &.{},
    repeatable: bool = true,

    pub const Reference = struct {
        text: []const u8,
        index: u32,
        kind: enum { type, constant },
    };
};

/// A built-in type's line, `std`'s `builtin String implements …` (design/generics.md, Interfaces and generics): what the type implements, read as a struct's line is. Of `?T`, the
/// instances `?X`, its conditions on its one type parameter, `param`.
pub const BuiltinLine = struct {
    /// `String`, a number type or `bool`; `?T` of `param` for the optionals.
    of: Type,
    param: ?Type = null,
    src: *const diag.Source,
    /// Offset of the word `builtin`, and the type as written, `?T`.
    at: u32,
    name: []const u8,
    implements: []const u32,
    implements_at: []const ast.Path,
    std_ifaces: std.EnumSet(StdIface),
    std_at: std.EnumArray(StdIface, u32),
    conditions: []const Condition,
};

/// A built-in type and the line that says what it implements: `arg` the type argument of
/// `?T`'s, as `Order` of `?Order`.
pub const LineOf = struct { line: *const BuiltinLine, arg: ?Type };

/// The module's types: its structs and enums, its type parameters, and the instances of
/// its generic types. An instance, as `Pair<u32, u8>`, is a struct or an enum of its own,
/// with its declaration's fields and variants for those type arguments, so a body reads
/// it as it reads any other. Each is made once, the first time it is named, so one
/// instance is one `Type` in the published store. Bodies make instances in a
/// private type job.
pub const Types = struct {
    arena: Allocator,
    diags: *diag.List,
    /// What the check is for: the C types our types are.
    target: @import("../target.zig").Target,
    packages: @import("tables.zig").PackageRows = .{},
    job: ?*type_job.Job = null,
    input: ?*const Types = null,
    files: []const @import("tables.zig").FileScope = &.{},
    list_allocator: ?Allocator = null,
    format_iface: ?u32 = null,
    frozen: C.Frozen(TypeInfo) = .{},
    list: std.ArrayList(TypeInfo) = .empty,
    /// Every built-in type's line `std` declares, at most one each (see `lineOf`).
    lines: []const BuiltinLine = &.{},
    /// Only spellings that resolve an alias. Kept by use or declaration site, never by
    /// Type: two declarations of the same type may write different names or none.
    type_spellings: type_job.Overlay(std.AutoHashMapUnmanaged(TypeSite, AliasSpelling), TypeSite, AliasSpelling) = .empty,
    /// A constant read is folded to a literal, which has no declaration of its own.
    constant_spellings: type_job.Overlay(std.AutoHashMapUnmanaged(*const C.Expr, AliasSpelling), *const C.Expr, AliasSpelling) = .empty,
    defaults: @import("field_defaults.zig").State = .{},

    /// Whether the fields of every declaration are read, so an instance can be given its
    /// own when it is made.
    ready: bool = false,
    /// What makes instances that nest without end, or types past `Type.max_depth`, reported
    /// once each, by where it is (see `claim`).
    endless: std.ArrayList(Place) = .empty,
    /// The functions `endlessCalls` reported, by index: `instantiate` makes no instance of
    /// one, which would nest without end, and be reported again at each function the
    /// instances pass through.
    endless_fns: std.ArrayList(u32) = .empty,
    /// What the instances being made are for, which an endless nesting is reported at: a
    /// generic struct or enum whose fields are being given types, or a generic function
    /// whose instance is being made. Null for a type a body names, which is as big as it
    /// is written, so has no limit.
    blame: ?Blame = null,
    /// Where a body check is: the statement or expression it is at, else the function, test
    /// or constant it checks. A type argument with too many `?` is reported there when
    /// `blame` is null (see `tooDeep`): only a body check gives one a type argument outside
    /// an instance.
    spot: ?Spot = null,
    /// The type arguments written for a type parameter that `std::Equality` or `std::Hash`
    /// constrains before `fns_ready`, which `checkStdLater` checks after.
    std_checks: std.ArrayList(StdCheck) = .empty,
    /// Whether every struct and enum is known to write its own `==` and `hash` or not, so
    /// a type argument can be checked against `std::Equality` and `std::Hash`.
    fns_ready: bool = false,
    /// The current Clone field path while a written hook's condition checks a different
    /// interface, which may in turn ask for Clone (see `CloneWalk`).
    clone_path: ?*const TypePath = null,
    /// The type `Self` names in the result of a function an interface requires of the type
    /// itself, `fn Self.new() Self`: a type parameter of no declaration, which conformance
    /// binds to the implementing type and a constraint to its type parameter (see
    /// `staticSelf`).
    static_self: ?Type = null,
    /// The parameters of function types written `own` on a type that moves before the
    /// fields of every struct and enum are read, as `fn(own Point)` in a field, which
    /// `checkOwnPlain` checks after: `own` on plain data doesn't compile.
    own_checks: std.ArrayList(OwnCheck) = .empty,
    /// The instances `fill` is giving their fields, innermost last: whether one is plain
    /// data isn't known until it returns (see `ownMeansNothing`).
    filling: std.ArrayList(u32) = .empty,
    /// Whether `ownMeansNothing` kept an `own` because what it was on held one of `filling`.
    unsure: bool = false,
    /// The instances whose fields `fill` gave while `unsure`, given them again once nothing
    /// is being filled.
    refill: std.ArrayList(u32) = .empty,
    /// The type arguments written for a package's generic struct or enum before
    /// `fns_ready`, which `checkPointerArgs` checks after, once an `export struct` is known
    /// to hold a raw pointer or not (see `pointerArg`).
    pointer_args: std.ArrayList(PointerArg) = .empty,
    /// Each type the compiler makes, by what it is (see `Made`), so it is made once and
    /// found again by a hash lookup rather than a linear scan for each type.
    made: type_job.Overlay(Made.Map, Made, u32) = .empty,
    /// Each struct, enum and interface `std` declares, by its name (`declaredName`), as
    /// `std::IoError` and `List`: what `stdType` finds.
    std_decls: std.StringHashMapUnmanaged(u32) = .empty,
    // Synthetic types need a source anchor, not a dependency on whichever
    // declaration happened to be first. Pick the anchors as the table grows.
    origin: ?*const diag.Source = null,
    std_origin: ?*const diag.Source = null,
    /// Each C function type `c_callbacks.fnType` made: one is found among these, as C says
    /// two are one (`fn_pointers.one`), which is no hash key, but no other type is scanned.
    c_fns: std.ArrayList(u32) = .empty,
    /// Each named function given an entry of an `export fn` type (`fn_pointers.zig`, `C.FnEntry`).
    fn_entries: std.ArrayList(FnEntry) = .empty,

    pub const FnEntry = struct { target: C.FnEntry.Target, type: Type, symbol: []const u8 };

    pub const typeAt = @import("tables.zig").storedTypeAt;
    pub const allTypes = @import("tables.zig").storedTypes;
    pub const typeSlice = @import("tables.zig").typeSlice;

    const Spot = struct { diags: *diag.List, src: *const diag.Source, at: u32 };

    /// Change a semantic property of a type already in the input. Cached
    /// answers and fields of freshly interned types only touch private slots.
    pub fn edit(ts: *Types, i: u32) !*TypeInfo {
        std.debug.assert(i >= ts.frozen.len);
        if (ts.job) |job| if (i < job.prefix) try job.edits.append(job.scratch, i);
        return ts.typeAt(i);
    }

    pub fn listAllocator(ts: *const Types) Allocator {
        return ts.list_allocator orelse ts.arena;
    }

    pub fn appendType(ts: *Types, info: TypeInfo) !void {
        try ts.list.append(ts.listAllocator(), info);
        if (ts.origin == null) ts.origin = info.src;
        if (ts.std_origin == null and info.src.in_std) ts.std_origin = info.src;
    }

    pub fn bookAllocator(ts: *const Types) Allocator {
        return if (ts.job) |job| job.scratch else ts.arena;
    }

    /// Whether `h`'s `name` is used, and declares; null when unused (see `Header.used`).
    fn cNameUse(ts: *const Types, h: *Header, name: []const u8) ?bool {
        if (ts.job) |job| {
            // An entry of the job's is new or an upgrade, so it wins.
            if (job.headers.getPtr(h)) |usage| if (usage.used.get(name)) |declares| return declares;
            return ts.input.?.cNameUse(h, name);
        }
        return h.used.get(name);
    }

    pub fn useCName(ts: *Types, h: *Header, name: []const u8, declares: bool) !void {
        if (ts.cNameUse(h, name)) |old| if (old or !declares) return;
        const used = if (ts.job) |job| &(try job.usage(h, ts.input.?)).used else &h.used;
        try used.put(ts.bookAllocator(), name, declares);
    }

    /// How many entries of `h`'s list `l` this check sees.
    pub fn cCount(ts: *const Types, h: *Header, comptime l: type_job.CList) usize {
        if (ts.job) |job| {
            if (job.headers.getPtr(h)) |usage| {
                const added = @field(usage, @tagName(l));
                return added.from + added.items.items.len;
            }
            return ts.input.?.cCount(h, l);
        }
        return @field(h, @tagName(l)).items.len;
    }

    /// Entry `k` of `h`'s list `l`, in the order the check added them.
    pub fn cEntry(ts: *const Types, h: *Header, comptime l: type_job.CList, k: usize) type_job.CItem(l) {
        if (ts.job) |job| {
            if (job.headers.getPtr(h)) |usage| {
                const added = @field(usage, @tagName(l));
                if (k >= added.from) return added.items.items[k - added.from];
            }
            return ts.input.?.cEntry(h, l, k);
        }
        return @field(h, @tagName(l)).items[k];
    }

    /// Adds `item` to `h`'s list `l`; returns its index.
    pub fn addC(ts: *Types, h: *Header, comptime l: type_job.CList, item: type_job.CItem(l)) !usize {
        const k = ts.cCount(h, l);
        const list = if (ts.job) |job| &@field(try job.usage(h, ts.input.?), @tagName(l)).items else &@field(h, @tagName(l));
        try list.append(ts.bookAllocator(), item);
        return k;
    }

    /// Where a type made now is first seen (see `TypeInfo.seen`): `spot`, else what
    /// `blame` names, as the generic function an instance of its body is made for.
    pub fn spotSeen(ts: *const Types) ?TypeInfo.Seen {
        if (ts.spot) |s| return .{ .src = s.src, .at = s.at, .written = false };
        const b = ts.blame orelse return null;
        return .{ .src = b.src, .at = b.at, .written = false };
    }

    /// A generic declaration, a type or a function, and type arguments of it.
    pub const InstanceKey = struct {
        generic: u32,
        args: []const Type,

        /// To a `u32`, an index or a position.
        pub const Map = std.HashMapUnmanaged(InstanceKey, u32, Context, std.hash_map.default_max_load_percentage);

        const Context = struct {
            pub fn hash(_: Context, k: InstanceKey) u64 {
                var h = std.hash.Wyhash.init(k.generic);
                h.update(std.mem.sliceAsBytes(k.args));
                return h.final();
            }

            pub fn eql(_: Context, a: InstanceKey, b: InstanceKey) bool {
                return a.generic == b.generic and std.mem.eql(Type, a.args, b.args);
            }
        };
    };

    /// A type the compiler makes, by what it is, to its index in `list`.
    pub const Made = union(enum) {
        /// An instance of a generic struct or enum (`instance`).
        instance: InstanceKey,
        /// The generic declaration of the arrays of a length (`array`).
        array: u64,
        /// The generic declaration of the function types of a shape, of one type or more
        /// (`function`).
        func: FuncShape,
        /// `fn()`, the one function type of no types: no instance, and no generic declaration.
        bare_func,
        /// The generic declaration of the raw pointers (`pointer`).
        pointer,
        /// The `export fn` type of a function type (`fn_pointers.written`).
        export_fn: Type,
        /// A struct or union of a `c.h`, by its spelling (`c_structs.recordType`). Behind a
        /// pointer, to keep every key as small as an instance's.
        c_record: *const CSpelling,

        pub const CSpelling = struct { header: []const u8, spelling: []const u8 };

        pub const Map = std.HashMapUnmanaged(Made, u32, Context, std.hash_map.default_max_load_percentage);

        const Context = struct {
            pub fn hash(_: Context, k: Made) u64 {
                var h = std.hash.Wyhash.init(@backingInt(std.meta.activeTag(k)));
                switch (k) {
                    .instance => |x| {
                        h.update(std.mem.asBytes(&x.generic));
                        h.update(std.mem.sliceAsBytes(x.args));
                    },
                    .array => |n| h.update(std.mem.asBytes(&n)),
                    .func => |f| {
                        h.update(&.{@intFromBool(f.ret)});
                        for (f.modes) |m| h.update(&.{@backingInt(m)});
                    },
                    .bare_func, .pointer => {},
                    .export_fn => |f| h.update(std.mem.asBytes(&f)),
                    .c_record => |r| {
                        h.update(r.header);
                        h.update(&.{0});
                        h.update(r.spelling);
                    },
                }
                return h.final();
            }

            pub fn eql(_: Context, a: Made, b: Made) bool {
                if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
                return switch (a) {
                    .instance => |x| x.generic == b.instance.generic and std.mem.eql(Type, x.args, b.instance.args),
                    .array => |n| n == b.array,
                    .func => |f| f.eql(b.func),
                    .bare_func, .pointer => true,
                    .export_fn => |f| f == b.export_fn,
                    .c_record => |r| std.mem.eql(u8, r.header, b.c_record.header) and std.mem.eql(u8, r.spelling, b.c_record.spelling),
                };
            }
        };
    };

    /// `unreached`: the index in `diags` of its report, while that is marked `unreached`.
    const Place = struct { src: *const diag.Source, at: u32, unreached: ?usize = null };

    /// Associate an annotation with the declaration whose type it gives.
    pub fn bindTypeSpelling(ts: *Types, src: *const diag.Source, written: ?ast.Name, start: u32) !void {
        const name = written orelse return;
        const spelling = ts.type_spellings.get(.{ .src = src, .start = name.start }) orelse return;
        try ts.type_spellings.put(ts.arena, .{ .src = src, .start = start }, spelling);
    }

    /// Whether the endless nesting of what is declared at `at` in `src` is still to report,
    /// which marks it reported.
    pub fn claim(ts: *Types, src: *const diag.Source, at: u32) !bool {
        for (ts.endless.items) |x| if (x.src == src and x.at == at) return false;
        try ts.endless.append(ts.bookAllocator(), .{ .src = src, .at = at });
        return true;
    }

    /// As `claim`, for what `b` blames. Found again where a test reaches it, as by an
    /// instance first made for a body no test reaches, its report is an error after all:
    /// the instance is compiled, and holds no type where the nesting stopped.
    fn claimFor(ts: *Types, b: Blame) !bool {
        for (ts.endless.items) |*x| if (x.src == b.src and x.at == b.at) {
            if (b.reached) if (x.unreached) |k| {
                std.debug.assert(ts.job == null);
                ts.diags.items.items[k].unreached = null;
                x.unreached = null;
            };
            return false;
        };
        return ts.claim(b.src, b.at);
    }

    /// Whether the instances of the function `sig` were found to nest without end, and
    /// reported for a body `reached` or not: an error, or a warning for one no test reaches
    /// (see `claimFor`).
    pub fn endlessFn(ts: *const Types, sig: *const Signature, reached: bool) bool {
        for (ts.endless.items) |x| if (x.src == sig.src and x.at == sig.name_start) return x.unreached == null or !reached;
        return false;
    }

    /// `made_by`: the current function instance, if any.
    /// `reached`: whether a test reaches the function, else its error is marked `unreached`,
    /// as an error in its body is.
    /// `via`: of a function, what the instance being made was called through.
    const Blame = struct { src: *const diag.Source, at: u32, name: []const u8, kind: enum { type, function }, made_by: ?u32 = null, reached: bool = true, via: Route = .constraint };

    /// What calls an instance of a function, other than a call that names it: a call of
    /// the function a constraint grants, `${}` or an interface, or what is compiled for each
    /// type a compiled body holds a value of, as a declared `==`. A function that
    /// calls itself without end goes through one of them, else `endlessCalls` reports it.
    pub const Route = enum {
        constraint,
        eq,
        ord,
        hash,
        drop,
        clone,
        format,
        index,
        table,

        /// What the instance is compiled for, as an error names it: of a type a body holds.
        pub fn held(v: Route) ?[]const u8 {
            return switch (v) {
                .eq => "`==`",
                .ord => "`<`",
                .hash => "`.hash()`",
                .drop => "drop",
                .clone => "`.clone()`",
                .index => "`[]`",
                .constraint, .format, .table => null,
            };
        }
    };

    /// Marks the error just added for `b`, just claimed, as in a function no test reaches,
    /// if it is (see `claimFor`).
    fn markUnreached(ts: *Types, b: Blame) void {
        if (b.reached) return;
        std.debug.assert(ts.job == null);
        const k = ts.diags.items.items.len - 1;
        ts.diags.items.items[k].unreached = b.name;
        ts.endless.items[ts.endless.items.len - 1].unreached = k;
    }

    const StdCheck = struct { src: *const diag.Source, at: u32, decl: []const u8, param: []const u8, text: []const u8, arg: Type, iface: StdIface, failed: bool = false };

    /// `own` before `arg`, of type `t`, in the function type `text`, at `own_at` in it.
    pub const OwnCheck = struct { src: *const diag.Source, at: u32, t: Type, text: []const u8, own_at: usize };

    /// Reports `x` when its type is plain data, as in `fn(own Point)`: a borrow of it is
    /// copied for nothing, as for a declaration's parameter. Needs `ready`. False when it
    /// is reported.
    pub fn ownPlain(ts: *Types, x: OwnCheck) !bool {
        if (!isPlainIn(ts.typeSlice(), x.t)) return true;
        const name = try typeNameIn(ts.diags.arena, ts.typeSlice(), x.t, x.src);
        try ownPlainAt(ts.diags, x.src, x.at, try ts.diags.print("`own` means nothing on {f}, which is plain data: a borrow of it can be copied for nothing", .{diag.an(name)}), try ts.diags.print("remove it: `{s}{s}`; a function of this type that changes the value copies it into a `var` in its body, as `var q: {s} = p`", .{ x.text[0..x.own_at], x.text[x.own_at + 4 ..], name }));
        return false;
    }

    /// Reports `own-plain` at `at`, a function type's parameter type written after `own `:
    /// its fix deletes `own `, which is plain data's type as the compiler writes it (see
    /// `function`). In words only where `own ` isn't just before `at`.
    pub fn ownPlainAt(diags: *diag.List, src: *const diag.Source, at: u32, message: []const u8, fix: []const u8) !void {
        if (at < 4 or !std.mem.eql(u8, src.text[at - 4 .. at], "own ")) return report(diags, src, at, "own-plain", message, fix);
        try diags.addEdit(src, at, "own-plain", message, fix, try diags.arena.dupe(diag.Piece, &.{.{ .start = at - 4, .end = at, .text = "" }}));
    }

    /// Type argument `arg` written at `at` in `src` for the generic struct or enum `decl`.
    pub const PointerArg = struct { src: *const diag.Source, at: u32, decl: u32, param: Type, arg: Type };

    /// Reports `x` when its type argument holds a raw pointer and its type is a package's
    /// (see `pointerArgText`). Needs `fns_ready`. False when it is reported.
    pub fn pointerArg(ts: *Types, x: PointerArg) !bool {
        if (!pointerParam(ts.typeSlice(), x.decl) or !holdsPointer(ts.typeSlice(), x.arg)) return true;
        const t = try ts.pointerArgText(x.decl, x.param, x.arg, null, x.src);
        try report(ts.diags, x.src, x.at, "pointer-argument", t.message, t.fix);
        return false;
    }

    /// Reports each of `pointer_args` that holds a raw pointer (see `pointerArg`).
    pub fn checkPointerArgs(ts: *Types) !void {
        for (ts.pointer_args.items) |x| _ = try ts.pointerArg(x);
    }

    /// The error for `decl`, a package's generic struct or enum, given `arg`, which holds a
    /// raw pointer, by `call` where a call's result is the instance (design/c-abi.md, A C
    /// handle, provisional): its functions are checked once for any type argument, so
    /// nothing in them knows that a value of it is a handle's pointer, used where it lies,
    /// and a view or a `.clone()` of one would copy it out of the handle. In the file `reader`.
    pub fn pointerArgText(ts: *Types, decl: u32, param: Type, arg: Type, call: ?struct { name: []const u8, gives: Type }, reader: *const diag.Source) !struct { message: []const u8, fix: []const u8 } {
        const items = ts.typeSlice();
        const d = infoAt(items, decl).*;
        const d_name = spelledIn(reader, d.src, d.name);
        const a = try typeNameIn(ts.diags.arena, items, arg, reader);
        const p = try typeNameIn(ts.diags.arena, items, param, reader);
        const k = arg.base().namedIndex().?;
        const bare = infoAt(items, k).pointer and infoAt(items, k).generic != k;
        const is = if (bare) try ts.diags.print("is a raw pointer, `{s}`", .{a}) else try ts.diags.print("`{s}`, holds a raw pointer", .{a});
        const lead = if (call) |x|
            try ts.diags.print("`{s}` gives {f}, whose `{s}` {s}", .{ x.name, diag.an(try typeNameIn(ts.diags.arena, items, x.gives, reader)), p, is })
        else if (bare)
            try ts.diags.print("`{s}` is a raw pointer, given for `{s}` of `{s}`, a generic type of this package", .{ a, p, d_name })
        else
            try ts.diags.print("`{s}` holds a raw pointer, and is given for `{s}` of `{s}`, a generic type of this package", .{ a, p, d_name });
        const message = try ts.diags.print("{s}: `{s}`'s functions are checked once, for any `{s}`, so none of them knows the pointer is a handle's, used where it lies, and a view or a `.clone()` of a `{s}` copies it out", .{ lead, d_name, p, p });
        // `Ptr<u8>` or `?Ptr<u8>` for the one type parameter: the field written `Ptr<T>`, and the type
        // argument what it points to.
        const opt = if (arg.isOptional()) "?" else "";
        // An `AnyPtr` points to no type a type argument could give.
        if (bare and infoAt(items, k).args[0] == .void)
            return .{ .message = message, .fix = try ts.diags.print("write the pointer in the type of `{s}`'s field, `{s}AnyPtr`, where its functions see one; or declare a struct of your own with {f} field", .{ d_name, opt, diag.an(a) }) };
        if (bare and d.args.len == 1) {
            const to = try typeNameIn(ts.diags.arena, items, infoAt(items, k).args[0], reader);
            return .{ .message = message, .fix = try ts.diags.print("write the pointer in the type of `{s}`'s field, `{s}Ptr<{s}>`, where its functions see one, and give `{s}` what it points to, `{s}<{s}>`; or declare a struct of your own with {f} field", .{ d_name, opt, p, d_name, d_name, to, diag.an(a) }) };
        }
        return .{ .message = message, .fix = try ts.diags.print("write the pointer in the type of `{s}`'s field, as `Ptr<{s}>`, where its functions see one; or declare a struct of your own with {f} field", .{ d_name, p, diag.an(a) }) };
    }

    /// Reports each of `own_checks` on plain data (see `ownPlain`).
    pub fn checkOwnPlain(ts: *Types) !void {
        for (ts.own_checks.items) |x| _ = try ts.ownPlain(x);
    }

    /// Reports each type argument of `std_checks` for interface `s` that doesn't meet it.
    /// One type argument gets one such error, as one checked at once does (see `withArgs`).
    pub fn checkStdLater(ts: *Types, s: StdIface) !void {
        for (ts.std_checks.items) |*x| if (x.iface == s) if (try stdUnmetFix(ts.diags, ts, x.arg, s, x.src)) |u| {
            const reported = for (ts.std_checks.items) |y| {
                if (y.failed and y.src == x.src and y.at == x.at) break true;
            } else false;
            x.failed = true;
            if (!reported) try report(ts.diags, x.src, x.at, "unmet-constraint", try ts.diags.print("`{s}` takes {f} that {s}, and `{s}` doesn't{s}", .{ x.decl, diag.an(x.param), s.meeting(), x.text, u.why }), u.fix);
        };
    }

    /// A wide substitution alone is not recursion: `Row<T, T, T, T>` can
    /// quadruple the argument size in one step. Bound growth only along a
    /// path back to the same declaration, independently of interning.
    const max_size = 64;

    pub fn grewTooFar(ts: *const Types, args: []const Type, first: []const Type) bool {
        return ts.argsSize(args) >= ts.argsSize(first) + max_size;
    }

    fn growing(ts: *const Types, g: u32, args: []const Type) bool {
        for (ts.filling.items) |i| {
            const ancestor = ts.typeAt(i);
            if (ancestor.generic == g) return ts.grewTooFar(args, ancestor.args);
        }
        return false;
    }

    pub fn reportGrowth(ts: *Types, b: Blame) !void {
        if (try ts.claimFor(b)) {
            if (b.kind == .type) {
                try ts.diags.add(b.src, b.at, "endless-instance", try ts.diags.print("`{s}` holds an instance of a generic type whose type arguments hold its own, which holds a bigger one, and so on without end", .{b.name}), try ts.diags.print("hold `{s}` itself, with its own type parameters, where it holds an instance of itself", .{b.name}));
            } else if (b.via == .constraint) {
                // A cycle `endlessCalls` can't see: through a function a constraint grants.
                try ts.diags.add(b.src, b.at, "endless-instance", try ts.diags.print("`{s}` calls itself through a function that a constraint grants, with a type argument that holds its own, so each instance calls a bigger one, without end", .{b.name}), try ts.diags.print("where `{s}` or a function it calls gives a type argument that holds a type parameter, give the type parameter itself; for a value that nests deeper each call, declare a type that holds itself through an `indirect` field", .{b.name}));
            } else if (b.via.held()) |how| {
                // Or through what is compiled for a type a body holds, as a declared `==`.
                try ts.diags.add(b.src, b.at, "endless-instance", try ts.diags.print("`{s}` holds a value of a bigger instance of a generic type, whose {s} is compiled with it, so each instance holds a bigger one, without end", .{ b.name, how }), try ts.diags.print("where `{s}` or a function it calls holds a value whose type arguments hold a type parameter, hold one whose type argument is the type parameter itself; for a value that nests deeper each call, declare a type that holds itself through an `indirect` field", .{b.name}));
            } else if (b.via == .format) {
                try ts.diags.add(b.src, b.at, "endless-instance", try ts.diags.print("`{s}` calls itself through `${{}}` on a bigger instance of a generic type, so each instance formats a bigger one, without end", .{b.name}), try ts.diags.print("where `{s}` or a function it calls formats a value whose type arguments hold a type parameter, format one whose type argument is the type parameter itself; for a value that nests deeper each call, declare a type that holds itself through an `indirect` field", .{b.name}));
            } else {
                try ts.diags.add(b.src, b.at, "endless-instance", try ts.diags.print("`{s}` passes a bigger instance of a generic type as an interface, whose functions are compiled with it, so each instance passes a bigger one, without end", .{b.name}), try ts.diags.print("where `{s}` or a function it calls passes as an interface a value whose type arguments hold a type parameter, pass one whose type argument is the type parameter itself; for a value that nests deeper each call, declare a type that holds itself through an `indirect` field", .{b.name}));
            }
            if (b.kind == .function) ts.markUnreached(b);
        }
    }

    /// The instance of the generic struct or enum `g` with type arguments `args`.
    pub fn instance(ts: *Types, g: u32, args: []const Type) error{OutOfMemory}!Type {
        for (args) |a| if (a == .err) return .err;
        const d = ts.typeAt(g).*;
        if (std.mem.eql(Type, args, d.args)) return Type.ofNamed(g);
        if (ts.blame) |b| if (ts.growing(g, args)) {
            try ts.reportGrowth(b);
            return .err;
        };
        if (ts.made.get(.{ .instance = .{ .generic = g, .args = args } })) |i| return Type.ofNamed(i);
        var open = false;
        for (args) |a| open = open or ts.isOpen(a);
        const name = try instanceName(ts.arena, ts.typeSlice(), d, args, null);
        var variants: ?[]TypeInfo.Variant = null;
        if (d.variants) |vs| {
            const out = try ts.arena.alloc(TypeInfo.Variant, vs.len);
            for (vs, out) |v, *o| o.* = .{ .name = v.name, .tuple = v.tuple };
            variants = out;
        }
        const i: u32 = @intCast(ts.typeSlice().len);
        const owned = try ts.arena.dupe(Type, args);
        try ts.made.put(ts.arena, .{ .instance = .{ .generic = g, .args = owned } }, i);
        try ts.appendType(.{
            .name = name,
            .src = d.src,
            .public = d.public,
            .name_start = d.name_start,
            .line = d.line,
            .in_test_file = d.in_test_file,
            .fields = &.{},
            .variants = variants,
            .is_error = d.is_error,
            .generic = g,
            .args = owned,
            .open = open,
            .pending = true,
            .pointer = d.pointer,
            .func = d.func,
            .drops = d.drops,
            .array = d.array,
            .made_by = if (ts.blame) |b| b.made_by else null,
            .seen = ts.spotSeen(),
        });
        if (ts.ready) try ts.fill(i);
        return Type.ofNamed(i);
    }

    /// The `List<u8>` instance for owned byte buffers.
    pub fn byteList(ts: *Types) !Type {
        return ts.listOf_(.u8);
    }

    /// `List<item>`.
    pub fn listOf_(ts: *Types, item: Type) !Type {
        return ts.instance(ts.std_decls.get("List").?, &.{item});
    }

    /// `Ptr<t>`, a raw pointer to a `t`; `AnyPtr` for `.void`.
    pub fn pointer(ts: *Types, t: Type) !Type {
        const g = ts.made.get(.pointer) orelse made: {
            const g: u32 = @intCast(ts.typeSlice().len);
            try ts.made.put(ts.arena, .pointer, g);
            const any = Type.ofNamed(g + 1);
            const origin = ts.origin.?;
            try ts.appendType(.{ .name = "*", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .generic = g, .args = try ts.arena.dupe(Type, &.{any}), .open = true, .pointer = true });
            try ts.appendType(.{ .name = "T", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .param = true, .open = true });
            break :made g;
        };
        return ts.instance(g, &.{t});
    }

    /// `[n]t`, an array of `n` items of `t`. Each length has a generic declaration of its
    /// own, made the first time, with a type parameter for the items and one field,
    /// `items`, of it (see `TypeInfo.array`). It is the compiler's, as a type of `std` is:
    /// a body sees no field of it.
    pub fn array(ts: *Types, n: u64, t: Type) !Type {
        const g = ts.made.get(.{ .array = n }) orelse made: {
            const g: u32 = @intCast(ts.typeSlice().len);
            try ts.made.put(ts.arena, .{ .array = n }, g);
            const param = Type.ofNamed(g + 1);
            const origin = ts.std_origin.?;
            const fields = try ts.arena.dupe(TypeInfo.Field, &.{.{ .name = "items", .start = 0, .type = param }});
            try ts.appendType(.{ .name = try std.fmt.allocPrint(ts.arena, "[{d}]", .{n}), .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = fields, .generic = g, .args = try ts.arena.dupe(Type, &.{param}), .open = true, .array = n });
            try ts.appendType(.{ .name = "T", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .param = true, .open = true });
            break :made g;
        };
        return ts.instance(g, &.{t});
    }

    /// The length of `t`, an array, and the type of its items; null for any other type, an
    /// optional of one included.
    pub fn arrayOf(ts: *const Types, t: Type) ?ArrayOf {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        const n = info.array orelse return null;
        if (info.generic == i) return null;
        return .{ .len = n, .item = info.args[0] };
    }

    const ArrayOf = struct { len: u64, item: Type };

    /// The type of the items `t` holds as a `List`, a slice or an array, which it is
    /// borrowed as a slice of; null for any other type.
    pub fn itemsOf(ts: *const Types, t: Type) ?Type {
        if (ts.listOf(t)) |l| return l.item;
        if (ts.arrayOf(t)) |a| return a.item;
        return null;
    }

    /// The function type of the shape `given`, with `args` the types of its parameters,
    /// then its return type. Each shape has a generic declaration of its own, made the
    /// first time, with a type parameter for each type. `own` on a parameter of concrete
    /// plain data means nothing, so it is dropped (see `ownMeansNothing`): `fn(own T)` with
    /// `Square` for `T` is `fn(Square)`, the type a program writes.
    pub fn function(ts: *Types, given: FuncShape, args: []const Type) error{OutOfMemory}!Type {
        var borrowed: ?[]C.Mode = null;
        for (given.modes, 0..) |mode, k| {
            if (mode != .own or !try ts.ownMeansNothing(args[k])) continue;
            if (borrowed == null) borrowed = try ts.arena.dupe(C.Mode, given.modes);
            borrowed.?[k] = .borrow;
        }
        const shape: FuncShape = .{ .modes = borrowed orelse given.modes, .ret = given.ret };
        // `fn()`, of no types, is no instance, and no generic declaration.
        const key: Made = if (args.len == 0) .bare_func else .{ .func = shape };
        if (ts.made.get(key)) |g| return if (args.len == 0) Type.ofNamed(g) else ts.instance(g, args);
        const g: u32 = @intCast(ts.typeSlice().len);
        const origin = ts.origin.?;
        if (args.len == 0) {
            try ts.made.put(ts.arena, .bare_func, g);
            try ts.appendType(.{ .name = "fn()", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .func = shape });
            return Type.ofNamed(g);
        }
        // The key holds `shape` as given, which may be a caller's: the declaration's copy is the one kept.
        const owned: FuncShape = .{ .modes = try ts.arena.dupe(C.Mode, shape.modes), .ret = shape.ret };
        try ts.made.put(ts.arena, .{ .func = owned }, g);
        const params = try ts.arena.alloc(Type, args.len);
        for (params, 0..) |*p, k| p.* = Type.ofNamed(g + 1 + @as(u32, @intCast(k)));
        try ts.appendType(.{ .name = "fn", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .generic = g, .args = params, .open = true, .func = owned });
        for (params) |_| try ts.appendType(.{ .name = "T", .src = origin, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .param = true, .open = true });
        return ts.instance(g, args);
    }

    /// Whether `own` on a function type's parameter of type `t` means nothing: `t` is
    /// concrete plain data, as `own-plain` refuses written (design/memory.md, Copies and moves), but no
    /// function type, where `own` limits it to a declared function, no slice and no
    /// interface. Plain data that isn't a primitive is known once the fields are (`ready`),
    /// so before, `own` stays. While `fill` gives instances their fields (only then is one
    /// pending), an instance `t` holds is given its own first; where `t` holds one being
    /// filled, as `Node<u32>` its field `visit: fn(own Node<T>)`, `own` stays until `fill`
    /// gives the fields again (`unsure`).
    pub fn ownMeansNothing(ts: *Types, t: Type) !bool {
        if (t == .err or ts.isOpen(t) or ts.funcOf(t) != null or ts.isSlice(t) or ts.ifaceIn(t) != null) return false;
        if (ts.primitive(t)) return true;
        if (!ts.ready) return false;
        var visited: Visited = .{};
        defer visited.deinit();
        if (ts.filling.items.len > 0 and !try ts.fillWithin(t, null, &visited)) {
            ts.unsure = true;
            return false;
        }
        return isPlainIn(ts.typeSlice(), t);
    }

    /// Gives each instance `t` holds in place, pending still, its fields (see `fill`);
    /// false where `t` holds one being filled, whose fields aren't known yet. It runs before
    /// `checkCycles`, so it may meet a type that holds itself (see `Visited`).
    fn fillWithin(ts: *Types, t: Type, path: ?*const TypePath, visited: *Visited) !bool {
        const b = t.base();
        if (b.isUnion()) return try ts.fillWithin(b.unionValue(), path, visited) and try ts.fillWithin(b.unionError(), path, visited);
        const i = b.namedIndex() orelse return true;
        // Settled with all it holds: none is pending or being filled.
        if (heldOf(ts.typeSlice(), i) != null) return true;
        if (std.mem.indexOfScalar(u32, ts.filling.items, i) != null) return false;
        if (visited.met(i, path)) return true;
        const here: TypePath = .{ .index = i, .parent = path };
        if (ts.typeAt(i).pending) try ts.fill(i);
        for (ts.typeAt(i).fields) |f| if (!f.indirect and !try ts.fillWithin(f.type, &here, visited)) return false;
        for (ts.typeAt(i).variants orelse &.{}) |v| for (v.fields) |f| {
            if (!f.indirect and !try ts.fillWithin(f.type, &here, visited)) return false;
        };
        return true;
    }

    /// What `t`, a function type, takes and returns; null for any other type, an optional
    /// of one included.
    pub fn funcOf(ts: *const Types, t: Type) ?FuncType {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        const shape = info.func orelse return null;
        if (info.generic == i) return null;
        return .{ .modes = shape.modes, .params = info.args[0..shape.modes.len], .ret = if (shape.ret) info.args[shape.modes.len] else null };
    }

    pub const FuncType = struct { modes: []const C.Mode, params: []const Type, ret: ?Type };

    /// Whether a value of type `t` is a primitive: a number, a `bool` or a function, or an
    /// optional or an array of one. Plain data too, and the only plain data copied as its
    /// turn comes where it is an argument or an operand, and copied where a loop gives
    /// it; any other value is read where it lies there (design/expressions.md, Literals, operators and expressions). Known
    /// before the fields of a struct are, unlike `moves`.
    pub fn primitive(ts: *const Types, t: Type) bool {
        const b = t.base();
        if (b.isUnion() or b == .string) return false;
        const i = b.namedIndex() orelse return true;
        const info = ts.typeAt(i);
        // A type parameter under a numeric constraint is a number, under `std::simd`'s a vector.
        if (info.param) return info.numeric.count() > 0 or info.lanes != null;
        // An array is one as its items are: `[4]u8` is a primitive, and `[4]Point` isn't.
        if (info.array != null and info.generic != i) return ts.primitive(info.args[0]);
        // A C function pointer is one, as a function value is (design/c-abi.md, C structs, unions and function pointers).
        if (info.pointer and info.generic != i) return @import("c_callbacks.zig").function(ts.typeSlice(), info.args[0]) != null;
        return info.func != null;
    }

    /// Whether a value of type `t` moves: it isn't plain data, as a `String`, a type
    /// parameter's value or a struct that holds one, and a `T!E` of one. Plain data is
    /// copied without a word (design/memory.md, Copies and moves), a raw pointer included. An interface
    /// value is a borrow, which only goes where an interface is taken: it counts as
    /// moving. So does a struct with a field whose type erred, which is not known to be
    /// plain data. Needs `ready`.
    pub fn moves(ts: *const Types, t: Type) bool {
        if (!isPlainIn(ts.typeSlice(), t)) return true;
        const i = t.base().namedIndex() orelse return false;
        return ts.typeAt(i).iface != null;
    }

    /// What a value of type `t` holds as a `List` or a slice, `[]T`: the type of its
    /// items, and the fields the compiler reads for `xs[i]` and `for x in xs`. Null for any
    /// other type.
    pub fn listOf(ts: *const Types, t: Type) ?ListOf {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.param) return null;
        const d = info.declName(ts, i);
        if (!std.mem.eql(u8, d, "List") and !std.mem.eql(u8, d, slice_decl)) return null;
        const r = info.record();
        const items = r.field("items") orelse return null;
        const n = r.field("count") orelse return null;
        return .{ .item = ts.pointee(info.fields[items].type) orelse return null, .items = items, .count = n };
    }

    pub const ListOf = struct { item: Type, items: u32, count: u32 };

    /// Whether `t` is a slice, `[]T`, an instance of `std`'s `Slice`: a view, never an
    /// owner, so it is not plain data, and nothing stores it.
    pub fn isSlice(ts: *const Types, t: Type) bool {
        return ts.sliceItem(t) != null;
    }

    /// What `t`, a slice, views items of; null for any other type. Known before the
    /// fields of an instance are.
    pub fn sliceItem(ts: *const Types, t: Type) ?Type {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.param or !std.mem.eql(u8, info.declName(ts, i), slice_decl)) return null;
        return info.args[0];
    }

    /// What the slice `t` is, or holds as an optional or a `T!E` of one, views items of: a
    /// type no field, item or owner holds. Null for any other type.
    pub fn sliceIn(ts: *const Types, t: Type) ?Type {
        if (t == .err) return null;
        const b = t.base();
        return ts.sliceItem(if (b.isUnion()) b.unionValue().base() else b);
    }

    /// `[]t`, a slice of `t`.
    pub fn slice(ts: *Types, t: Type) !Type {
        return ts.instance(ts.std_decls.get(slice_decl).?, &.{t});
    }

    /// The types of the keys and values of a value of type `t`, a `Map`, for a message or a
    /// fix. Null for any other type.
    pub fn mapOf(ts: *const Types, t: Type) ?MapOf {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.param or !std.mem.eql(u8, info.declName(ts, i), "Map")) return null;
        return .{ .key = info.args[0], .value = info.args[1] };
    }

    pub const MapOf = struct { key: Type, value: Type };

    /// The type of the items of a value of type `t`, a `Set`, for a message or a fix. Null for
    /// any other type.
    pub fn setOf(ts: *const Types, t: Type) ?Type {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.param or !std.mem.eql(u8, info.declName(ts, i), "Set")) return null;
        return info.args[0];
    }

    /// What a value of type `t` holds as a `std::Mutex` or a `std::ReadWriteMutex`, `rw`: the
    /// type of its data, and its two fields by index, the state the C locks and the address
    /// of the data (`std/mutex.kova`, `std/read_write_mutex.kova`), which the `lock` statement
    /// reaches. Null for any other type.
    pub fn mutexOf(ts: *const Types, t: Type) ?MutexOf {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param or !info.src.in_std) return null;
        const name = ts.typeAt(info.decl(i)).name;
        const rw = std.mem.eql(u8, name, "std::ReadWriteMutex");
        if (!rw and !std.mem.eql(u8, name, "std::Mutex")) return null;
        const r = info.record();
        return .{ .item = info.args[0], .state = r.field("state") orelse return null, .value = r.field("value") orelse return null, .rw = rw };
    }

    pub const MutexOf = struct { item: Type, state: u32, value: u32, rw: bool };

    /// The field `generation` of `t`, a `std::Handle`, by index: odd in every handle a
    /// handle map gives, so never 0 (see `C.TypeDecl.null_field`). Null for any other type.
    pub fn handleGeneration(ts: *const Types, t: Type) ?u32 {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param or !info.src.in_std or !std.mem.eql(u8, ts.typeAt(info.decl(i)).name, "std::Handle")) return null;
        return info.record().field("generation");
    }

    /// The type of the values a value of type `t` holds as a `std::HandleMap`. Null for any
    /// other type.
    pub fn handleMapOf(ts: *const Types, t: Type) ?Type {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.param or !std.mem.eql(u8, info.declName(ts, i), "std::HandleMap")) return null;
        return info.args[0];
    }

    /// What holds what `object[…]` names, for a message: a slice only views it.
    pub const Holder = enum {
        list,
        slice,
        array,

        /// Its name in a message.
        pub fn word(h: Holder) []const u8 {
            return @tagName(h);
        }
    };

    /// The type of what `object[…]` names in a value of type `t`: an item of a list or an
    /// array. Null for any other type.
    pub fn indexed(ts: *const Types, t: Type) ?Type {
        if (ts.listOf(t)) |l| return l.item;
        if (ts.arrayOf(t)) |a| return a.item;
        return null;
    }

    /// What holds what `object[…]` names in a value of type `t`, which `indexed` accepts.
    pub fn holder(ts: *const Types, t: Type) Holder {
        if (ts.arrayOf(t) != null) return .array;
        if (ts.isSlice(t)) return .slice;
        return .list;
    }

    /// What `t`, a raw pointer, points to; null for any other type.
    pub fn pointee(ts: *const Types, t: Type) ?Type {
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (!info.pointer or info.generic == i) return null;
        return info.args[0];
    }

    /// Gives instance `i` its fields, and those of its variants: its declaration's, with
    /// each type parameter replaced by its type argument; again once no instance is being
    /// filled where `ownMeansNothing` wasn't sure (`unsure`).
    pub fn fill(ts: *Types, i: u32) !void {
        std.debug.assert(ts.job == null or i >= ts.job.?.prefix);
        ts.typeAt(i).pending = false;
        try ts.filling.append(ts.bookAllocator(), i);
        const outer = ts.unsure;
        ts.unsure = false;
        try ts.giveFields(i);
        _ = ts.filling.pop();
        ts.typeAt(i).settled = true;
        if (ts.unsure) try ts.refill.append(ts.bookAllocator(), i);
        ts.unsure = outer;
        // The modes of a function type in a field never change whether a type is plain
        // data, so once nothing is being filled, the fields given again are the ones meant.
        if (ts.filling.items.len == 0) while (ts.refill.pop()) |j| try ts.giveFields(j);
    }

    fn giveFields(ts: *Types, i: u32) !void {
        const t = ts.typeAt(i).*;
        const d = ts.typeAt(t.generic.?).*;
        const outer = ts.blame;
        defer ts.blame = outer;
        if (outer == null) ts.blame = .{ .src = d.src, .at = d.name_start, .name = try std.fmt.allocPrint(ts.arena, "{s}<{s}>", .{ ownName(d), try typeArgsText(ts.arena, ts.typeSlice(), d.args, d.src) }), .kind = .type };
        const fields = try ts.substFields(d.fields, d.args, t.args);
        ts.typeAt(i).fields = fields;
        for (d.variants orelse &.{}, 0..) |v, k| {
            const vf = try ts.substFields(v.fields, d.args, t.args);
            ts.typeAt(i).variants.?[k].fields = vf;
        }
    }

    /// Gives every instance made before the declarations' fields were read its own.
    pub fn fillPending(ts: *Types, first: u32) !void {
        ts.ready = true;
        for (ts.allTypes().local[first - ts.frozen.len ..]) |*t| if (t.c_record == null) {
            t.settled = !t.pending and !t.param;
        };
        var i = first;
        while (i < ts.typeSlice().len) : (i += 1) {
            if (ts.typeAt(i).pending) try ts.fill(i);
        }
    }

    fn substFields(ts: *Types, fields: []const TypeInfo.Field, from: []const Type, to: []const Type) ![]TypeInfo.Field {
        const out = try ts.arena.alloc(TypeInfo.Field, fields.len);
        for (fields, out) |f, *o| {
            o.* = f;
            o.type = try ts.subst(f.type, from, to);
        }
        return out;
    }

    /// `static_self`, made the first time an interface requires a function of the type
    /// itself, in `src`.
    pub fn staticSelf(ts: *Types, src: *const diag.Source) !Type {
        if (ts.static_self) |t| return t;
        const t = Type.ofNamed(@intCast(ts.typeSlice().len));
        try ts.appendType(.{ .name = "Self", .src = src, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .param = true, .open = true });
        ts.static_self = t;
        return t;
    }

    /// `t`, the signature's type of a function an interface requires of the type itself,
    /// with `to` for its `Self`: the implementing type, or a type parameter it constrains.
    pub fn bindSelf(ts: *Types, t: ?Type, to: Type) !?Type {
        const self = ts.static_self orelse return t;
        return try ts.subst(t orelse return null, &.{self}, &.{to});
    }

    /// `t` with each type parameter of `from` replaced by the type of `to` in its place.
    pub fn subst(ts: *Types, t: Type, from: []const Type, to: []const Type) error{OutOfMemory}!Type {
        if (t == .err) return .err;
        if (from.len == 0 or !ts.isOpen(t)) return t;
        const b = t.base();
        var r: Type = undefined;
        if (b.isUnion()) {
            const v = try ts.subst(b.unionValue(), from, to);
            const e = try ts.subst(b.unionError(), from, to);
            r = Type.errorUnion(v, e);
        } else {
            const i = b.namedIndex().?;
            const info = ts.typeAt(i).*;
            if (info.param) {
                r = for (from, to) |f, x| {
                    if (f == b) break x;
                } else b;
            } else {
                const args = try ts.arena.alloc(Type, info.args.len);
                for (info.args, args) |a, *o| o.* = try ts.subst(a, from, to);
                r = if (info.func) |f| try ts.function(f, args) else try ts.instance(info.generic.?, args);
            }
        }
        if (r != .err and @as(u32, r.depth()) + t.depth() > Type.max_depth) {
            try ts.tooDeep(r.depth(), t.depth());
            return .err;
        }
        for (0..t.depth()) |_| r = r.optional();
        return r;
    }

    /// Reports `outer` `?` put around a type argument that has `inner`, past `Type.max_depth`:
    /// at what `blame` names, else at `spot`, else, when a path neither sets, at the start
    /// of the first source rather than crashing.
    fn tooDeep(ts: *Types, inner: u32, outer: u32) !void {
        const why = try ts.diags.print("{d} `?`, {d} around a type argument with {d}, and a type has at most {d}", .{ inner + outer, outer, inner, Type.max_depth });
        const b = ts.blame orelse {
            const s = ts.spot orelse Spot{ .diags = ts.diags, .src = ts.origin.?, .at = 0 };
            const lc = s.src.lineCol(s.at);
            for (s.diags.items.items) |d| {
                if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, s.src.name) and std.mem.eql(u8, d.name, "optional-depth")) return;
            }
            return s.diags.add(s.src, s.at, "optional-depth", try ts.diags.print("this makes a type with {s}", .{why}), "give a value whose type has fewer `?`; to tell apart more kinds of nothing than a few `?` do, use an enum with a variant for each");
        };
        if (!try ts.claimFor(b)) return;
        const fix = if (b.kind == .type)
            try ts.diags.print("where `{s}` holds an instance of itself, hold `{s}` itself, with its own type parameters; else give it a type argument with fewer `?`", .{ b.name, b.name })
        else
            try ts.diags.print("where `{s}` calls itself, call it with its own type parameters; else give it a type argument with fewer `?`", .{b.name});
        try ts.diags.add(b.src, b.at, "optional-depth", try ts.diags.print("`{s}` makes a type with {s}", .{ b.name, why }), fix);
        ts.markUnreached(b);
    }

    /// Whether `t` holds a type parameter.
    pub fn isOpen(ts: *const Types, t: Type) bool {
        if (t == .err) return false;
        const b = t.base();
        if (b.isUnion()) return ts.isOpen(b.unionValue()) or ts.isOpen(b.unionError());
        const i = b.namedIndex() orelse return false;
        return ts.typeAt(i).open;
    }

    /// The count of types `t` is written with: 1 for `u32`, 2 for `Box<u32>`.
    fn size(ts: *const Types, t: Type) u32 {
        const i = t.base().namedIndex() orelse return 1;
        const info = ts.typeAt(i).*;
        var n: u32 = 1;
        if (info.generic != null and info.generic.? != i) for (info.args) |a| {
            n += ts.size(a);
        };
        return n;
    }

    /// The count of types `args` are written with (see `size`).
    fn argsSize(ts: *const Types, args: []const Type) u32 {
        var n: u32 = 0;
        for (args) |a| n += ts.size(a);
        return n;
    }

    /// The type parameter of `t` that comes first, if it holds one.
    pub fn firstParam(ts: *const Types, t: Type) ?Type {
        if (t == .err) return null;
        const b = t.base();
        if (b.isUnion()) return ts.firstParam(b.unionValue()) orelse ts.firstParam(b.unionError());
        const i = b.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param) return b;
        if (!info.open) return null;
        for (info.args) |a| if (ts.firstParam(a)) |p| return p;
        return null;
    }

    /// The first type parameter of `params` that `t` holds and `bound` gives no type yet.
    pub fn firstUnbound(ts: *const Types, params: []const Type, bound: []const ?Type, t: Type) ?Type {
        for (params, bound) |p, b| if (b == null and ts.mentions(t, p)) return p;
        return null;
    }

    /// The number of times `t` names the type parameter `param`.
    pub fn count(ts: *const Types, t: Type, param: Type) u32 {
        if (t == .err) return 0;
        const b = t.base();
        if (b.isUnion()) return ts.count(b.unionValue(), param) + ts.count(b.unionError(), param);
        const i = b.namedIndex() orelse return 0;
        if (b == param) return 1;
        var n: u32 = 0;
        if (ts.typeAt(i).generic != i) for (ts.typeAt(i).args) |a| {
            n += ts.count(a, param);
        };
        return n;
    }

    /// The interface `t` is or holds, as `Writer` in `?Writer` or `Pair<Writer, u8>`.
    pub fn ifaceIn(ts: *const Types, t: Type) ?u32 {
        if (t == .err) return null;
        const b = t.base();
        if (b.isUnion()) return ts.ifaceIn(b.unionValue()) orelse ts.ifaceIn(b.unionError());
        const i = b.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.iface != null) return i;
        // A function type that takes an interface holds none: each call borrows one.
        if (info.generic == i or info.func != null) return null;
        for (info.args) |a| if (ts.ifaceIn(a)) |k| return k;
        return null;
    }

    /// The sealed capability `t` names, if any (design/effects.md, Effects).
    pub fn capability(ts: *const Types, t: Type) ?Capability {
        const i = t.namedIndex() orelse return null;
        return ts.typeAt(i).capability();
    }

    /// Whether `t` is `[]String`, as `main`'s `args` is.
    pub fn isStrings(ts: *const Types, t: Type) bool {
        return if (ts.sliceItem(t)) |x| x == .string else false;
    }

    /// Whether `t` is the concrete capability `std::Io`.
    pub fn isIo(ts: *const Types, t: Type) bool {
        const i = t.namedIndex() orelse return false;
        const info = ts.typeAt(i).*;
        return info.src.in_std and std.mem.eql(u8, info.name, "std::Io");
    }

    /// Whether `t` is `testing::World`, a simulated fixture.
    pub fn isTestingWorld(ts: *const Types, t: Type) bool {
        const i = t.namedIndex() orelse return false;
        const info = ts.typeAt(i).*;
        return info.src.in_std and std.mem.eql(u8, info.name, testing_world);
    }

    /// The capability `t` is or holds, as `?std::Io` or `List<std::Io>` do. A function type
    /// that takes one holds none: each call borrows it.
    pub fn capabilityIn(ts: *const Types, t: Type) ?Capability {
        if (t == .err) return null;
        const b = t.base();
        if (b.isUnion()) return ts.capabilityIn(b.unionValue()) orelse ts.capabilityIn(b.unionError());
        const i = b.namedIndex() orelse return null;
        const info = ts.typeAt(i);
        if (info.capability()) |k| return k;
        if (info.generic == i or info.func != null) return null;
        for (info.args) |a| if (ts.capabilityIn(a)) |k| return k;
        return null;
    }

    /// The interface `t` is, when it is one and not an optional of one.
    pub fn iface(ts: *const Types, t: Type) ?*Iface {
        const i = t.namedIndex() orelse return null;
        return ts.typeAt(i).iface;
    }

    /// Whether a value of type `t` can be borrowed where interface `to` is taken: `t` is a
    /// struct or an enum that implements it, or one that extends it, for an instance whose
    /// type arguments meet the line's condition, or a type parameter constrained by one of
    /// those. `std::Error` takes an error type, or a type parameter it constrains.
    pub fn satisfies(ts: *const Types, t: Type, to: u32) bool {
        return ts.satisfiesBut(t, to, &.{});
    }

    /// As `satisfies`, with the type parameters `met` taken to meet any condition (see
    /// `unequalBut`).
    pub fn satisfiesBut(ts: *const Types, t: Type, to: u32, met: []const Type) bool {
        if (ts.typeAt(to).iface.?.every) return t != .err and !t.isUnion() and ts.ifaceIn(t) == null;
        if (ts.typeAt(to).iface.?.threads) return t != .err and !t.isUnion() and ts.ifaceIn(t) == null and ts.threadBound(t) == null;
        if (ts.lineOf(t)) |l| {
            for (l.line.implements) |k| {
                if (ts.typeAt(k).iface.?.reaches(k, to) and ts.unmetLine(l, .{ .iface = k }, met) == null) return true;
            }
            return false;
        }
        const i = t.namedIndex() orelse return false;
        const info = ts.typeAt(i).*;
        if (info.iface != null) return false;
        if (ts.typeAt(to).iface.?.errors) return info.is_error;
        if (info.param) {
            if (std.mem.indexOfScalar(Type, met, t) != null) return true;
            for (info.constraints) |k| if (ts.typeAt(k).iface.?.reaches(k, to)) return true;
            return false;
        }
        for (ts.typeAt(info.decl(i)).implements) |k| {
            if (ts.typeAt(k).iface.?.reaches(k, to) and ts.unmetCondition(i, .{ .iface = k }, met) == null) return true;
        }
        return false;
    }

    /// Of a struct or an enum `t` whose declaration implements interface `to`, or one that
    /// extends it, the condition its type arguments don't meet: why it doesn't satisfy `to`.
    /// Null when it does, or its declaration names no such interface.
    pub fn unmetFor(ts: *const Types, t: Type, to: u32) ?Unmet {
        if (ts.lineOf(t)) |l| {
            var first: ?Unmet = null;
            for (l.line.implements) |k| {
                if (!ts.typeAt(k).iface.?.reaches(k, to)) continue;
                const u = ts.unmetLine(l, .{ .iface = k }, &.{}) orelse return null;
                if (first == null) first = u;
            }
            return first;
        }
        const i = t.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param or info.iface != null) return null;
        var first: ?Unmet = null;
        for (ts.typeAt(info.decl(i)).implements) |k| {
            if (!ts.typeAt(k).iface.?.reaches(k, to)) continue;
            const u = ts.unmetCondition(i, .{ .iface = k }, &.{}) orelse return null;
            if (first == null) first = u;
        }
        return first;
    }

    /// A condition of a type's line that an instance's type argument doesn't meet.
    pub const Unmet = struct {
        /// The declaration whose line holds it, and the condition; or the built-in type's
        /// line that holds it, `decl` then unread.
        decl: u32,
        line: ?*const BuiltinLine = null,
        cond: Condition,
        /// The type argument, and the type in it that keeps it from meeting the condition.
        arg: Type,
        blocker: Type,
        /// `?T`'s line on one of the walk's interfaces, given an optional `T`: met by the
        /// item, yet a `??T` has no form on the wire (`unmetLine`).
        nested: bool = false,
    };

    /// Whether interface `i` is `serde::Serialize` or `serde::Deserialize`.
    pub fn walkIface(ts: *const Types, i: u32) bool {
        return ts.std_decls.get("serde::Serialize") == i or ts.std_decls.get("serde::Deserialize") == i;
    }

    /// The line of built-in type `t`, as `String`'s or `?T`'s; null for any other type, and
    /// for one `std` writes no line for, as `[4]u8`.
    pub fn lineOf(ts: *const Types, t: Type) ?LineOf {
        if (t == .err) return null;
        for (ts.lines) |*l| {
            if (l.param != null) {
                if (t.isOptional()) return .{ .line = l, .arg = t.item() };
            } else if (l.of == t) return .{ .line = l, .arg = null };
        }
        return null;
    }

    /// The first condition on `on` of built-in type `l`'s line that its type argument
    /// doesn't meet, the type parameters `met` taken to meet any (see `unmetCondition`).
    pub fn unmetLine(ts: *const Types, l: LineOf, on: Target, met: []const Type) ?Unmet {
        const a = l.arg orelse return null;
        // `?T` is on the wire for a `T` that isn't optional itself: a null is one null there,
        // so a `??T`'s inner null would read back as the outer's. Other constraints, such as equality, still apply.
        if (a.isOptional() and on == .iface and ts.walkIface(on.iface)) for (l.line.conditions) |c| if (c.on.eql(on))
            return .{ .decl = 0, .line = l.line, .cond = c, .arg = a, .blocker = a, .nested = true };
        for (l.line.conditions) |c| if (c.on.eql(on)) {
            if (ts.lacking(a, c.bound, met)) |b| return .{ .decl = 0, .line = l.line, .cond = c, .arg = a, .blocker = b };
        };
        return null;
    }

    /// The first condition on `on` of the line of instance `i`'s declaration that its type
    /// arguments don't meet, the type parameters `met` taken to meet any.
    pub fn unmetCondition(ts: *const Types, i: u32, on: Target, met: []const Type) ?Unmet {
        const info = ts.typeAt(i).*;
        const d = info.decl(i);
        const decl = ts.typeAt(d).*;
        // The compiler's `hash` hashes an optional's item: a type argument it needs ends
        // up as a field, of it or of another type it names.
        const field = on.eql(.{ .std = .hash }) and !decl.own_hash;
        for (decl.conditions) |c| if (c.on.eql(on)) {
            if (c.parameter >= info.args.len) continue;
            const a = info.args[c.parameter];
            const blocker = if (field and c.bound.eql(.{ .std = .hash })) ts.unhashedField(a, met) else ts.lacking(a, c.bound, met);
            if (blocker) |b| return .{ .decl = d, .cond = c, .arg = a, .blocker = b };
        };
        return null;
    }

    /// The type that keeps `t` from implementing `bound`, `t` itself or one in its type
    /// arguments, with the type parameters `met` taken to; null when it does.
    pub fn lacking(ts: *const Types, t: Type, bound: Target, met: []const Type) ?Type {
        return switch (bound) {
            .iface => |k| if (ts.satisfiesBut(t, k, met)) null else t,
            .std => |si| switch (si) {
                .eq => ts.unequalBut(t, met),
                .hash => ts.unhashedBut(t, met),
                .ord => if (ts.orderedBut(t, met)) null else t,
                .clone => if (ts.cloneBlocker(t, met)) |b| b.type else null,
                .format, .any_thread => null,
            },
        };
    }

    /// A missing proof, and the requirement that would give it to an open parameter.
    pub const CloneBlocker = struct {
        type: Type,
        bound: Target = .{ .std = .clone },
    };

    pub fn uncloned(ts: *const Types, t: Type) ?Type {
        return if (ts.cloneBlocker(t, &.{})) |b| b.type else null;
    }

    pub fn cloneBlocker(ts: *const Types, t: Type, met: []const Type) ?CloneBlocker {
        var walk: CloneWalk = .{ .types = ts, .met = met };
        defer walk.visited.deinit();
        return walk.check(t, ts.clone_path);
    }

    /// A clone follows copied fields, not type arguments, except when it calls a written
    /// hook: then only the hook's declared condition matters. A walk stops on the first
    /// blocker, so each field on a recursive or shared path only needs to be checked once.
    const CloneWalk = struct {
        types: *const Types,
        met: []const Type,
        visited: Visited = .{},

        fn check(w: *CloneWalk, t: Type, path: ?*const TypePath) ?CloneBlocker {
            if (t == .err) return null;
            const b = t.base();
            if (b.isUnion()) return w.check(b.unionValue(), path) orelse w.check(b.unionError(), path);
            const i = b.namedIndex() orelse return null;
            const ts = w.types;
            const info = ts.typeAt(i).*;
            if (info.param) return if (info.constraint_error or info.std_ifaces.contains(.clone) or
                info.numeric.count() != 0 or info.lanes != null or std.mem.indexOfScalar(Type, w.met, b) != null) null else .{ .type = b };
            if (info.iface != null or ts.isSlice(b)) return .{ .type = b };
            if (info.pointer or info.func != null or w.visited.met(i, path)) return null;
            const here: TypePath = .{ .index = i, .parent = path };
            if (info.drops) {
                const decl = ts.typeAt(info.decl(i)).*;
                if (!decl.std_ifaces.contains(.clone)) return .{ .type = b };
                for (decl.conditions) |cond| if (cond.on.eql(.{ .std = .clone }) and cond.parameter < info.args.len) {
                    const arg = info.args[cond.parameter];
                    if (cond.bound.eql(.{ .std = .clone })) {
                        if (w.check(arg, &here)) |blocker| return blocker;
                    } else {
                        // A conditional interface may itself need Clone. Reuse only the
                        // active path, not the visited set, since its alternatives can fail.
                        const mutable = @constCast(ts);
                        const old = ts.clone_path;
                        mutable.clone_path = &here;
                        defer mutable.clone_path = old;
                        if (ts.lacking(arg, cond.bound, w.met)) |blocker| return .{ .type = blocker, .bound = cond.bound };
                    }
                };
                return null;
            }
            const helpers = @import("helpers.zig");
            if (helpers.handlePointer(ts.typeSlice(), info) != null or helpers.cOwner(ts.typeSlice(), info) != null) return .{ .type = b };
            for (info.fields) |f| if (w.check(f.type, &here)) |u| return u;
            for (info.variants orelse &.{}) |v| for (v.fields) |f| if (w.check(f.type, &here)) |u| return u;
            return null;
        }
    };

    /// The type that keeps `t` from having `==`, and from being the type argument of one
    /// that `std::Equality` constrains, or null when it has it. The numbers, `bool` and
    /// `String` have it, and so does an optional or an array of a type that has it. A
    /// struct or an enum has it when its line names `std::Equality`, for an instance whose
    /// type arguments meet the line's condition on it; a type parameter, when
    /// `std::Equality` constrains it. So the type found is a type parameter, an interface,
    /// or a struct or an enum that doesn't name `std::Equality`, as `Socket` in
    /// `Pair<u32, Socket>`.
    pub fn unequal(ts: *const Types, t: Type) ?Type {
        return ts.unequalBut(t, &.{});
    }

    /// As `unequal`, with the type parameters `met` taken to have `==`: those of the generic
    /// type whose fields the compiler's `==` compares (see `derivedFields`).
    pub fn unequalBut(ts: *const Types, t: Type, met: []const Type) ?Type {
        if (t == .err) return null;
        const b = t.base();
        // A vector's `==` gives a mask, one `bool` per lane (design/expressions.md, SIMD vectors).
        if (b.isLanes()) return b;
        if (b.isUnion()) return ts.unequalBut(b.unionValue(), met) orelse ts.unequalBut(b.unionError(), met);
        const i = b.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param) return if (info.std_ifaces.contains(.eq) or std.mem.indexOfScalar(Type, met, b) != null) null else b;
        if (info.iface != null) return b;
        // A C function pointer is tested against `null` only.
        if (info.pointer) return if (info.generic != i and @import("c_callbacks.zig").function(ts.typeSlice(), info.args[0]) != null) b else null;
        // An array compares its items in order, as `==` on two of them does.
        if (info.array != null and info.generic != i) return ts.unequalBut(info.args[0], met);
        const d = ts.typeAt(info.decl(i)).*;
        if (!d.std_ifaces.contains(.eq)) return b;
        if (ts.unmetCondition(i, .{ .std = .eq }, met)) |u| return u.blocker;
        return null;
    }

    /// Whether `t` has `<`, and can be the type argument of a type parameter that
    /// `std::Order` constrains: a number, a `String`, a struct or an enum that
    /// implements `std::Order`, for an instance that meets its line's condition, or a
    /// type parameter it constrains.
    pub fn ordered(ts: *const Types, t: Type) bool {
        return ts.orderedBut(t, &.{});
    }

    fn orderedBut(ts: *const Types, t: Type, met: []const Type) bool {
        if (t.isNumber() or t == .string) return true;
        const i = t.namedIndex() orelse return false;
        const info = ts.typeAt(i).*;
        if (info.iface != null) return false;
        if (info.param) return info.std_ifaces.contains(.ord) or std.mem.indexOfScalar(Type, met, t) != null;
        if (!ts.typeAt(info.decl(i)).std_ifaces.contains(.ord)) return false;
        return ts.unmetCondition(i, .{ .std = .ord }, met) == null;
    }

    /// Whether `t` has `.hash()`, and can be the type argument of a type parameter that
    /// `std::Hash` constrains: an integer, a `bool`, a `String`, an array of a type that
    /// has it, a struct or an enum that implements `std::Hash`, for an instance that meets
    /// its line's condition, or a type parameter it constrains.
    pub fn hashed(ts: *const Types, t: Type) bool {
        return ts.unhashed(t) == null;
    }

    /// The type that keeps `t` from having `.hash()`, as `unequal` finds the one that keeps
    /// it from `==`, or null when it has it. A float has none, and neither has an optional:
    /// only a field holds one, which the compiler's `hash` reads.
    pub fn unhashed(ts: *const Types, t: Type) ?Type {
        return ts.unhashedBut(t, &.{});
    }

    /// As `unhashed`, with the type parameters `met` taken to hash (see `unequalBut`).
    fn unhashedBut(ts: *const Types, t: Type, met: []const Type) ?Type {
        if (t == .err or t.isInt() or t == .bool or t == .string) return null;
        const i = t.namedIndex() orelse return t;
        const info = ts.typeAt(i).*;
        if (info.param) return if (info.std_ifaces.contains(.hash) or std.mem.indexOfScalar(Type, met, t) != null) null else t;
        if (info.iface != null) return t;
        // An array hashes its items in order, as it compares them.
        if (info.array != null and info.generic != i) return ts.unhashedBut(info.args[0], met);
        const d = ts.typeAt(info.decl(i)).*;
        if (!d.std_ifaces.contains(.hash)) return t;
        if (ts.unmetCondition(i, .{ .std = .hash }, met)) |u| return u.blocker;
        return null;
    }

    /// What the compiler's `==` or `hash` (`bound`), or a module's interface, needs of
    /// `params`, the type parameters of declaration `self`, to compare, hash or implement
    /// a field of type `t`: each as a type parameter, by its place, and an interface it must
    /// implement. Through an optional, an array, and the line's conditions of the struct or
    /// enum `t` is an instance of. A type that lacks `bound` adds none (its field has its
    /// error, see `derivedFields`), nor does `self` itself with its own parameters: a type
    /// that holds itself needs what its other fields need.
    pub fn needsOf(ts: *const Types, arena: Allocator, t: Type, params: []const Type, bound: Target, self: u32, out: *std.ArrayList(Need)) error{OutOfMemory}!void {
        return needsIn(ts.typeSlice(), arena, t, params, bound, self, out);
    }

    /// A type parameter, by its place, and an interface it must implement (see `needsOf`).
    pub const Need = struct { parameter: u32, bound: Target };

    /// Why `t`, a struct or an enum that names `si`'s interface (`.eq` or `.hash`), lacks
    /// its function: the condition of its line that its type arguments don't meet. Null when
    /// it has the function, or isn't such an instance.
    pub fn whyLacks(ts: *const Types, t: Type, si: StdIface) ?Unmet {
        const i = t.base().namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param or info.iface != null or info.generic == null) return null;
        const d = ts.typeAt(info.decl(i)).*;
        if (!d.std_ifaces.contains(si)) return null;
        return ts.unmetCondition(i, .{ .std = si }, &.{});
    }

    /// Why a value of type `t` stays on the thread it was made on, which a `spawn` line
    /// asks it not to (design/concurrency.md, Starting a task): what in it has no
    /// `std::AnyThread`. Every type has it from its fields, but a raw pointer; a struct or
    /// an enum of a package that holds one has it by naming it; a type parameter by its
    /// constraint; an interface value is a capability, or its interface says it. In `std`'s
    /// own types a `Ptr<T>` field counts as the `T`s it holds. Null when `t` has it.
    pub fn threadBound(ts: *const Types, t: Type) ?ThreadBound {
        var walk: ThreadWalk = .{};
        var walked: Walked = .empty;
        defer walked.deinit(arena_backing.allocator);
        return ts.threadBoundIn(t, null, &walk, &walked);
    }

    /// The types a walk of `threadBound` has walked whole and not kept, each of which it met
    /// again finds nothing. A walk ends at the first bound it finds, so each walked before
    /// found nothing on its path P; met again on another path Q, it is reached from the type
    /// on P just past what P and Q share, walked whole too, on that shared path alone, with
    /// nothing found: what it reaches past Q, that type reached past the shared path. Without
    /// it, a wide tree whose types each meet one on their path again is walked once per path.
    const Walked = std.AutoHashMapUnmanaged(u32, void);

    // Skip cycles on the current field path, not types past an arbitrary depth.
    const ThreadPath = struct { index: u32, depth: u32, parent: ?*const ThreadPath };

    /// What a walk of `threadBoundIn` met that keeps a type's answer from being kept
    /// (`TypeInfo.thread`): a type not `settled`, and the shallowest type on the path it met
    /// again, whose answer depends on the path to it.
    const ThreadWalk = struct { settled: bool = true, met: u32 = std.math.maxInt(u32) };

    fn threadBoundIn(ts: *const Types, t: Type, path: ?*const ThreadPath, walk: *ThreadWalk, walked: *Walked) ?ThreadBound {
        if (t == .err) return null;
        const b = t.base();
        if (b.isUnion()) return ts.threadBoundIn(b.unionValue(), path, walk, walked) orelse ts.threadBoundIn(b.unionError(), path, walk, walked);
        const i = b.namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.param) {
            walk.settled = false;
            return if (info.std_ifaces.contains(.any_thread)) null else .{ .param = b };
        }
        // An `export fn` type has it, as code isn't tied to a thread.
        if (info.pointer and info.generic != i) return if (@import("fn_pointers.zig").ours(ts.typeSlice(), b) != null) null else .{ .pointer = b };
        if (ts.capability(b) != null or info.func != null) return null;
        if (info.iface != null) return if (info.std_ifaces.contains(.any_thread)) null else .{ .iface = b };
        if (info.thread == .known) return info.thread.known;
        if (walked.contains(i)) {
            // What it met on this path is not known: as if the first type on it.
            walk.met = 0;
            return null;
        }
        var ancestor = path;
        while (ancestor) |a| : (ancestor = a.parent) {
            if (a.index == i) {
                walk.met = @min(walk.met, a.depth);
                return null;
            }
        }
        const here: ThreadPath = .{ .index = i, .depth = if (path) |p| p.depth + 1 else 0, .parent = path };
        var inner: ThreadWalk = .{ .settled = info.settled };
        const bound = ts.threadFields(i, &here, &inner, walked);
        // Worked out once per type, not at each type that holds it: exponential in how deep
        // a type that holds two or more of one nests. Kept once the fields of every
        // type are given for good (`fns_ready`, after `checkCycles`), and only where it is
        // the answer on every path to it: the walk met no type on its path again, or found
        // nothing where it met only types below `i`, each walked whole by its own loop. A
        // bound found past a type met again is the first of what that type didn't skip,
        // which depends on the path: kept, it would change another type's message.
        const anywhere = inner.met == std.math.maxInt(u32) or (bound == null and inner.met >= here.depth);
        if (i >= ts.frozen.len and ts.fns_ready and inner.settled and anywhere) {
            ts.typeAt(i).thread = .{ .known = bound };
        } else if (bound == null) {
            // Not kept, it is walked again only at a cost: out of memory, it is.
            walked.put(arena_backing.allocator, i, {}) catch {};
        }
        walk.settled = walk.settled and inner.settled;
        walk.met = @min(walk.met, inner.met);
        return bound;
    }

    /// What in the fields of struct or enum `i` has no `std::AnyThread` (see `threadBound`).
    fn threadFields(ts: *const Types, i: u32, here: *const ThreadPath, walk: *ThreadWalk, walked: *Walked) ?ThreadBound {
        const info = ts.typeAt(i).*;
        const b = Type.ofNamed(i);
        const d = ts.typeAt(info.decl(i)).*;
        if (!info.src.in_std and d.std_ifaces.contains(.any_thread)) return null;
        const own = !info.src.in_std and !info.exported and info.c_record == null;
        for ([_]bool{ true, false }) |direct| {
            const lists = if (info.variants) |vs| vs else &[_]TypeInfo.Variant{};
            const decl_lists = if (d.variants) |vs| vs else &[_]TypeInfo.Variant{};
            var k: usize = 0;
            while (true) : (k += 1) {
                const fields = if (info.variants != null) (if (k < lists.len) lists[k].fields else break) else (if (k == 0) info.fields else break);
                const declared = if (d.variants != null) decl_lists[k].fields else d.fields;
                for (fields, 0..) |f, j| {
                    var ft = f.type;
                    // `std`'s `Ptr<T>` counts as the `T`s it holds; a package's is its own, and
                    // so is a type argument that is one, as the items of a `[2]Ptr<u8>`.
                    if (info.src.in_std and ts.isRaw(declared[j].type)) ft = ts.typeAt(ft.base().namedIndex().?).args[0];
                    if (direct) {
                        // What `holdsPointer` reads is given for good where `Held` is.
                        if (own) if (ft.base().namedIndex()) |x| if (heldOf(ts.typeSlice(), x) == null) {
                            walk.settled = false;
                        };
                        if (own and holdsPointer(ts.typeSlice(), ft)) return .{ .handle = .{ .holder = b, .field = f.name, .field_type = f.type } };
                        // A `c::` type may hold a pointer on another target.
                        if (own and f.c_written != null) return .{ .handle = .{ .holder = b, .field = f.name, .field_type = f.type, .written = f.c_written } };
                        continue;
                    }
                    if (ts.threadBoundIn(ft, here, walk, walked)) |x| return x;
                }
            }
        }
        // A type argument a field doesn't hold, as `std::Handle<T>`'s, has no say.
        return null;
    }

    /// Whether `t` is a raw pointer, `Ptr<T>` or `?Ptr<T>`.
    fn isRaw(ts: *const Types, t: Type) bool {
        const i = t.base().namedIndex() orelse return false;
        return ts.typeAt(i).pointer and ts.typeAt(i).generic != i;
    }

    pub const ThreadBound = union(enum) {
        /// A type parameter with no `std::AnyThread` constraint.
        param: Type,
        /// A raw pointer, given bare.
        pointer: Type,
        /// An interface value that is no capability, of an interface that doesn't say it.
        iface: Type,
        /// A struct or an enum of a package that holds a raw pointer, `field`, and doesn't
        /// name `std::AnyThread`.
        /// `written`: the field's type as written, where it names a `c::` type, which may
        /// hold a pointer on another target.
        handle: struct { holder: Type, field: []const u8, field_type: Type, written: ?[]const u8 = null },
    };

    /// The first field of `t`, a struct or an enum of a package's, on the way to what
    /// keeps it on its thread (see `threadBound`), for a message; null for another type.
    pub fn threadVia(ts: *const Types, t: Type) ?struct { name: []const u8, type: Type } {
        const i = t.base().namedIndex() orelse return null;
        const info = ts.typeAt(i).*;
        if (info.src.in_std or info.param) return null;
        for (info.fields) |f| if (ts.threadBound(f.type) != null) return .{ .name = f.name, .type = f.type };
        for (info.variants orelse &.{}) |v| for (v.fields) |f| if (ts.threadBound(f.type) != null) return .{ .name = f.name, .type = f.type };
        return null;
    }

    /// The type that keeps a field of type `t` out of the compiler's `hash`, with the type
    /// parameters `met` taken to hash: as `unhashedBut`, but an optional's item is hashed.
    pub fn unhashedField(ts: *const Types, t: Type, met: []const Type) ?Type {
        if (t == .err) return null;
        if (t.isOptional()) return ts.unhashedField(t.item(), met);
        return ts.unhashedBut(t, met);
    }

    /// Adds each type parameter `t` holds to `out`, once, in the order written.
    pub fn paramsIn(ts: *const Types, arena: Allocator, t: Type, out: *std.ArrayList(Type)) !void {
        if (t == .err) return;
        const b = t.base();
        if (b.isUnion()) {
            try ts.paramsIn(arena, b.unionValue(), out);
            return ts.paramsIn(arena, b.unionError(), out);
        }
        const i = b.namedIndex() orelse return;
        const info = ts.typeAt(i).*;
        if (info.param) {
            if (std.mem.indexOfScalar(Type, out.items, b) == null) try out.append(arena, b);
            return;
        }
        if (info.generic == i) return;
        for (info.args) |a| try ts.paramsIn(arena, a, out);
    }

    /// Whether `t` names the type parameter `param`.
    pub fn mentions(ts: *const Types, t: Type, param: Type) bool {
        if (t == .err) return false;
        const b = t.base();
        if (b.isUnion()) return ts.mentions(b.unionValue(), param) or ts.mentions(b.unionError(), param);
        const i = b.namedIndex() orelse return false;
        if (b == param) return true;
        for (ts.typeAt(i).args) |a| if (ts.mentions(a, param)) return true;
        return false;
    }

    /// Whether `t` names the type parameter `param` behind a raw pointer, as `?Ptr<T>`,
    /// `[]?Ptr<T>` and `?Ptr<?Ptr<T>>` do.
    pub fn mentionsBehind(ts: *const Types, t: Type, param: Type) bool {
        return ts.mentionsUnder(t, param, false);
    }

    /// `mentionsBehind`, where `under` is whether `t` is inside a raw pointer already.
    fn mentionsUnder(ts: *const Types, t: Type, param: Type, under: bool) bool {
        if (t == .err) return false;
        const b = t.base();
        if (b.isUnion()) return ts.mentionsUnder(b.unionValue(), param, under) or ts.mentionsUnder(b.unionError(), param, under);
        const i = b.namedIndex() orelse return false;
        if (b == param) return under;
        const info = ts.typeAt(i).*;
        const inside = under or (info.pointer and info.generic != i);
        for (info.args) |x| if (ts.mentionsUnder(x, param, inside)) return true;
        return false;
    }
};

/// The type arguments `args` as written between `<` and `>`, in the file `reader` (see
/// `typeNameIn`): `u32, String`.
pub fn typeArgsText(arena: Allocator, types: Infos, args: []const Type, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, k| try out.print(arena, "{s}{s}", .{ if (k > 0) ", " else "", try typeNameIn(arena, types, a, reader) });
    return out.items;
}

/// The name of the instance of the generic declaration `d` with type arguments `args`, in
/// the file `reader` (see `typeNameIn`): `Tree<u32>`, `Ptr<Point>`, `AnyPtr`, `[]u8`, `[4]u8`,
/// `fn(u32) bool`.
fn instanceName(arena: Allocator, types: Infos, d: TypeInfo, args: []const Type, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    if (d.func) |f| return functionName(arena, types, f, args, reader, null);
    var name: std.ArrayList(u8) = .empty;
    if (d.pointer) {
        if (args[0] == .void) return "AnyPtr";
        try name.print(arena, "Ptr<{s}>", .{try typeNameIn(arena, types, args[0], reader)});
    } else if (std.mem.eql(u8, d.name, slice_decl)) {
        try name.print(arena, "[]{s}", .{try typeNameIn(arena, types, args[0], reader)});
    } else if (d.array) |n| {
        try name.print(arena, "[{d}]{s}", .{ n, try typeNameIn(arena, types, args[0], reader) });
    } else {
        try name.print(arena, "{s}<{s}>", .{ spelledIn(reader, d.src, d.name), try typeArgsText(arena, types, args, reader) });
    }
    return name.items;
}

/// `spellings` overrides the display of a parameter or result for a diagnostic only.
pub fn functionName(arena: Allocator, types: Infos, f: FuncShape, args: []const Type, reader: ?*const diag.Source, spellings: ?[]const ?[]const u8) error{OutOfMemory}![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(arena, "fn(");
    for (f.modes, 0..) |m, k| {
        const n = if (spellings) |s| s[k] else null;
        try name.print(arena, "{s}{s}{s}", .{ if (k > 0) ", " else "", modeWord(m), n orelse try typeNameIn(arena, types, args[k], reader) });
    }
    try name.append(arena, ')');
    if (f.ret) {
        const k = f.modes.len;
        const n = if (spellings) |s| s[k] else null;
        try name.print(arena, " {s}", .{n orelse try typeNameIn(arena, types, args[k], reader)});
    }
    return name.items;
}

/// The name of `x`, a `TypeInfo`, a `Record` or a `Signature`, as the file `reader` writes
/// it (see `spelledIn`): `Tree` of a generic declaration, `Tree<u32>` of an instance,
/// `Shape.Circle` of a variant's record, `Point.new` of a function.
pub fn namedIn(arena: Allocator, types: Infos, x: anytype, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    if (@typeInfo(@TypeOf(x)) == .pointer) return namedIn(arena, types, x.*, reader);
    if (@TypeOf(x) == Record) {
        const of = try namedIn(arena, types, x.of, reader);
        const v = x.variant orelse return of;
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ of, x.of.variants.?[v].name.text });
    }
    if (@TypeOf(x) == TypeInfo) if (x.generic) |g| if (reader != null and !std.mem.eql(Type, infoAt(types, g).args, x.args)) return instanceName(arena, types, infoAt(types, g).*, x.args, reader);
    return spelledIn(reader, x.src, x.name);
}

/// A type's name as the source of the file `reader` writes it, as `??u8`, `?u8!E` or
/// `!E`, given the module's structs and enums: a type its own module declares is
/// bare there (see `spelledIn`). Null: as another module's file names it, for a name kept.
pub fn typeNameIn(arena: Allocator, types: Infos, ty: Type, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    const b = ty.base();
    const name = if (b.namedIndex()) |i|
        // A generic struct or enum, as its own declaration names it: `Tree<T>`, and `[]T`
        // for the slice's.
        if (infoAt(types, i).generic == i and std.mem.eql(u8, infoAt(types, i).name, slice_decl)) try std.fmt.allocPrint(arena, "[]{s}", .{try typeArgsText(arena, types, infoAt(types, i).args, reader)}) else if (infoAt(types, i).generic == i and infoAt(types, i).array != null) try std.fmt.allocPrint(arena, "{s}{s}", .{ infoAt(types, i).name, try typeArgsText(arena, types, infoAt(types, i).args, reader) }) else if (infoAt(types, i).generic == i) try std.fmt.allocPrint(arena, "{s}<{s}>", .{ spelledIn(reader, infoAt(types, i).src, infoAt(types, i).name), try typeArgsText(arena, types, infoAt(types, i).args, reader) }) else try namedIn(arena, types, infoAt(types, i).*, reader)
    else if (b.isUnion()) blk: {
        const v = b.unionValue();
        const value = try typeNameIn(arena, types, v, reader);
        const e = b.unionError().namedIndex().?;
        const err = spelledIn(reader, infoAt(types, e).src, infoAt(types, e).name);
        const result = try resultSpelling(arena, v, value, err);
        // An optional of a `T!E`, which no written type holds.
        break :blk if (ty.isOptional()) try std.fmt.allocPrint(arena, "({s})", .{result}) else result;
    } else if (b == .string) "String" else @tagName(b);
    // A C function pointer, null or not, by its typedef's name, `c::cmp_fn`, else as C
    // writes it.
    if (ty.depth() <= 1) if (b.namedIndex()) |i| if (infoAt(types, i).pointer and infoAt(types, i).generic != i) if (infoAt(types, i).args[0].namedIndex()) |k| if (infoAt(types, k).c_record) |r| if (r.function != null) {
        // An `export fn` type, its types as `reader` names them, says null itself, `?export fn(…)`.
        if (r.export_fn) |x| return std.fmt.allocPrint(arena, "{s}export {s}", .{ if (ty.isOptional()) "?" else "", try typeNameIn(arena, types, x.func, reader) });
        return r.pointer_shown.?;
    };
    if (!ty.isOptional()) return name;
    // A `?*` to a C struct a typedef of the pointer names, by that name: `c::gzFile`,
    // which takes no `?` of its own.
    if (ty.depth() == 1) if (b.namedIndex()) |i| if (infoAt(types, i).pointer and infoAt(types, i).generic != i) if (infoAt(types, i).args[0].namedIndex()) |k| if (infoAt(types, k).c_record) |r| if (r.pointer_shown) |shown| return shown;
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, '?', ty.depth());
    try out.appendSlice(arena, name);
    return out.items;
}

/// The spelling of a `T!E` whose value, of type `v`, is written `value`, and whose error is
/// written `err`: `!E` where there is no value. `?` binds tighter than `!`, so an optional
/// value takes no parentheses, as `?u8!E`.
pub fn resultSpelling(arena: Allocator, v: Type, value: []const u8, err: []const u8) ![]const u8 {
    if (v == .void) return std.fmt.allocPrint(arena, "!{s}", .{err});
    return std.fmt.allocPrint(arena, "{s}!{s}", .{ value, err });
}

/// The struct, enum or interface `text` names, written in `file`. A type of `std` is known
/// by its whole name, as `std::Handle`, and in `std`'s own source also by its bare name;
/// a built-in container, `List` or `Map`, by its bare name in every file. One of another
/// module of the package is named after that module, as `text::Word`, through the file's
/// imports; one of the file's own module, bare.
pub fn typeIndex(map: *const @import("tables.zig").Names, file: *const FileScope, text: []const u8) ?u32 {
    const src = file.src;
    var buf: [256]u8 = undefined;
    const sep = std.mem.lastIndexOf(u8, text, "::") orelse {
        // A type of a module of `std` other than its root, as `std::fs`, is its module's
        // there, else `std`'s.
        if (src.in_std) return map.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ src.module, text }) catch return null) orelse
            map.get(std.fmt.bufPrint(&buf, "std::{s}", .{text}) catch return null);
        // A module's own `List`, which has had its error (`builtin-name`), is the one its
        // module names, so its functions attach to it; a type written `List` there is
        // `.err` (`moduleType`).
        const own = if (src.prefix().len == 0) map.get(text) else map.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ src.prefix(), text }) catch return null);
        if (own == null and isBuiltinName(text)) return map.get(std.fmt.bufPrint(&buf, "std::{s}", .{text}) catch return null);
        return own;
    };
    // A program writes a slice `[]T`, never by the name of its declaration.
    if (std.mem.eql(u8, text, slice_decl)) return null;
    const head = text[0..sep];
    if (std.mem.eql(u8, head, "std")) return map.get(text);
    const m = file.lookup(head) orelse return null;
    const prefix = file.modules.prefixes[m];
    if (prefix.len == 0) return map.get(text[sep + 2 ..]);
    return map.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, text[sep + 2 ..] }) catch return null);
}

/// The name of the struct of `std` every slice, `[]T`, is an instance of.
pub const slice_decl = "std::Slice";

/// The fixture the test runner passes to a simulated test.
const testing_world = "testing::World";

/// `std`'s seeded generator (`std/random/random.kova`): plain data, of which a copy
/// draws what the original draws.
pub const generator = "random::PredictableGenerator";

/// The module of `std` whose functions call the OS (`std/os/os.kova`), which only `std`'s own
/// source imports. The compiler supplies its bodies.
pub const os_path = "std::os";

/// A module of `std` that only `std`'s own source imports: what it holds, the word for what
/// `std` does with its functions, and where a program does the job instead, for the errors
/// of an import, a call or a type of it outside `std`.
pub const StdOnly = struct { path: []const u8, holds: []const u8, verb: []const u8, instead: []const u8 };

/// The module of `std` that attaches the functions of the vector and mask types
/// (`std/vectors/vectors.kova`), which a build reaches where a file names one of the types
/// (`ast.File.names_lanes`). The compiler supplies its bodies.
pub const vectors_path = "std::vectors";

pub const std_only = [_]StdOnly{
    .{ .path = os_path, .holds = "the calls to the OS that `std` makes", .verb = "makes", .instead = "I/O is a function of a module that takes `io`, as `stdout::print(text, io)`" },
    .{ .path = vectors_path, .holds = "the functions of the vector and mask types", .verb = "attaches", .instead = "a vector's functions are called on it or its type, as `v.sum()` and `f32x8.load(xs)`, with no import" },
    .{ .path = "std::der", .holds = "the DER reader that `std::x509` and `std::crypto` share", .verb = "calls", .instead = "a certificate is read through `x509::Certificate.parse(bytes)`, an ECDSA signature through `key.verify(crypto::SignatureAlgorithm.EcdsaSha256Der, message, signature)`" },
    .{ .path = "std::radix", .holds = "the shared machinery of `std::base32`, `std::base64` and `std::base64url`", .verb = "calls", .instead = "import the encoding by name, as `import std::base64`, then call `base64::encode(bytes)` or `base64::decode(text)`" },
    .{ .path = "std::password_kdf", .holds = "the Argon2id backend for `std::crypto`", .verb = "calls", .instead = "import `std::crypto` and call `crypto::hash_password(pw, io)`, `crypto::verify_password(pw, stored)` or `crypto::password_needs_rehash(stored)`" },
};

/// The module only `std` imports whose path is `path`, null for any other.
pub fn stdOnlyOf(path: []const u8) ?StdOnly {
    for (std_only) |s| if (std.mem.eql(u8, s.path, path)) return s;
    return null;
}

/// The two kinds of capability (design/effects.md, Effects): `std::Io`, the world outside
/// the program, and `std::Cpu`, how tasks run. Only a parameter or a local holds one,
/// whole, under its kind's name, and a function takes at most one, last.
pub const Capability = enum {
    io,
    cpu,
    capability, // sealed common interface, named only by std

    /// The capability named `name`, as `std::Io`.
    pub fn named(name: []const u8) ?Capability {
        if (std.mem.eql(u8, name, "std::Io")) return .io;
        if (std.mem.eql(u8, name, "std::Cpu")) return .cpu;
        if (std.mem.eql(u8, name, "std::Capability")) return .capability;
        return null;
    }

    /// The capability methods a program can name, apart from compiler-supplied hashing.
    pub fn publicMethod(k: Capability, name: []const u8) bool {
        return isOneOf(name, &.{ "format", "cancelled", "timed_out" }) or
            (k == .io and isOneOf(name, &.{ "within", "until", "cpu" })) or
            (k == .cpu and isOneOf(name, &.{ "until", "parallelism" }));
    }

    /// The type name: `std::Io`.
    pub fn typeName(k: Capability) []const u8 {
        return switch (k) {
            .io => "std::Io",
            .cpu => "std::Cpu",
            .capability => "std::Capability",
        };
    }

    /// The name a value of it takes, `io`, as a parameter.
    pub fn word(k: Capability) []const u8 {
        return @tagName(k);
    }

    /// The parameter that takes it, as a fix writes it: `io: std::Io`.
    pub fn param(k: Capability) []const u8 {
        return switch (k) {
            .io => "io: std::Io",
            .cpu => "cpu: std::Cpu",
            .capability => "capability: std::Capability",
        };
    }

    /// The fix for one held where none can be: a parameter of each function that needs it.
    pub fn passFix(k: Capability, diags: *diag.List) ![]const u8 {
        return diags.print("take `{s}` as the last parameter of each function that needs it, and pass `{s}` down{s}", .{ k.param(), k.word(), if (k == .io) " from `main`" else "" });
    }

    /// Where a real one comes from, for a message.
    pub fn source(k: Capability) []const u8 {
        return switch (k) {
            .io => "start-up gives `main` one, and the test runner a test that takes one",
            .cpu => "a program derives one with `let cpu = io.cpu()`",
            .capability => "a program uses `io: std::Io` or derives `let cpu = io.cpu()`",
        };
    }
};

/// `Types.needsOf` over the type table `list`.
pub fn needsIn(list: Infos, arena: Allocator, t: Type, params: []const Type, bound: Target, self: u32, out: *std.ArrayList(Types.Need)) error{OutOfMemory}!void {
    var checked: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer checked.deinit(arena_backing.allocator);
    return needsWalk(list, arena, t, params, bound, self, out, &checked);
}

fn needsWalk(list: Infos, arena: Allocator, t: Type, params: []const Type, bound: Target, self: u32, out: *std.ArrayList(Types.Need), clone_checked: *std.AutoHashMapUnmanaged(u32, void)) error{OutOfMemory}!void {
    if (t == .err) return;
    const b = t.base();
    if (b.isUnion()) {
        try needsWalk(list, arena, b.unionValue(), params, bound, self, out, clone_checked);
        return needsWalk(list, arena, b.unionError(), params, bound, self, out, clone_checked);
    }
    const i = b.namedIndex() orelse return;
    const info = infoAt(list, i).*;
    if (info.param) {
        const k = std.mem.indexOfScalar(Type, params, b) orelse return;
        for (out.items) |n| if (n.parameter == k and n.bound.eql(bound)) return;
        return out.append(arena, .{ .parameter = @intCast(k), .bound = bound });
    }
    if (info.iface != null or info.pointer) return;
    if (info.array != null and info.generic != i) return needsWalk(list, arena, info.args[0], params, bound, self, out, clone_checked);
    const di = info.decl(i);
    const d = infoAt(list, di).*;
    if (bound.eql(.{ .std = .clone })) {
        if ((try clone_checked.getOrPut(arena_backing.allocator, i)).found_existing) return;
        if (!info.drops) {
            const helpers = @import("helpers.zig");
            if (info.func != null or std.mem.eql(u8, d.name, slice_decl) or helpers.handlePointer(list, info) != null or helpers.cOwner(list, info) != null) return;
            for (info.fields) |f| try needsWalk(list, arena, f.type, params, bound, self, out, clone_checked);
            for (info.variants orelse &.{}) |v| for (v.fields) |f| try needsWalk(list, arena, f.type, params, bound, self, out, clone_checked);
            return;
        }
    } else if (di == self and std.mem.eql(Type, info.args, params)) {
        // The type itself, with its own parameters: what it needs is what its other
        // fields do. With other arguments, as `P<B, A>` in `P<A, B>`, use its line.
        return;
    }
    const on: Target = switch (bound) {
        .std => |si| if (d.std_ifaces.contains(si)) bound else return,
        .iface => |k| for (d.implements) |j| {
            if (infoAt(list, j).iface.?.reaches(j, k)) break Target{ .iface = j };
        } else return,
    };
    for (d.conditions) |c| if (c.on.eql(on) and c.parameter < info.args.len) {
        try needsWalk(list, arena, info.args[c.parameter], params, c.bound, self, out, clone_checked);
    };
}

test "threadBound: a wide tree that meets a type on its path again, walked once per query" {
    const src: diag.Source = .{ .name = "t.kova", .text = "", .line_starts = &.{} };
    // `N0 { x: u32, back: indirect H }`, `N{k} { a: N{k-1}, b: N{k-1} }` and `H { t:
    // indirect N{n} }`: each `N{k}` meets `N{n}` on its path again, so none is kept, and
    // without `Walked` the walk takes 2^60 steps. Then `N{n}` gains a last field of a
    // type parameter with no `std::AnyThread`, found past the whole tree.
    const n = 60;
    const h = n + 1;
    const p = n + 2;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ts: Types = .{ .arena = arena.allocator(), .diags = undefined, .target = @import("../host/target.zig").target, .fns_ready = true };
    var fields: [n + 2][3]TypeInfo.Field = undefined;
    for (0..n + 1) |k| fields[k] = if (k == 0)
        .{ .{ .name = "x", .start = 0, .type = .u32 }, .{ .name = "back", .start = 0, .type = .ofNamed(h), .indirect = true }, undefined }
    else
        .{ .{ .name = "a", .start = 0, .type = .ofNamed(@intCast(k - 1)) }, .{ .name = "b", .start = 0, .type = .ofNamed(@intCast(k - 1)) }, .{ .name = "z", .start = 0, .type = .ofNamed(p) } };
    fields[h][0] = .{ .name = "t", .start = 0, .type = .ofNamed(n), .indirect = true };
    for (0..n + 2) |k| try ts.appendType(.{ .name = "N", .src = &src, .name_start = 0, .line = 0, .in_test_file = false, .fields = fields[k][0..if (k == h) 1 else 2], .settled = true });
    try ts.appendType(.{ .name = "P", .src = &src, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .param = true });
    try std.testing.expect(ts.threadBound(.ofNamed(n)) == null);
    // Its answer is kept, as the first type of its walk; the rest are walked again.
    try std.testing.expect(ts.typeAt(n).thread == .known);
    try std.testing.expect(ts.typeAt(n - 1).thread == .unknown);
    try std.testing.expect(ts.threadBound(.ofNamed(n - 1)) == null);
    ts.typeAt(n).fields = &fields[n];
    ts.typeAt(n).thread = .unknown;
    const bound = ts.threadBound(.ofNamed(n)) orelse return error.TestExpectedBound;
    try std.testing.expectEqual(Type.ofNamed(p), bound.param);
}
