//! Record layout code adapted from https://github.com/mahkoh/repr-c
//! Licensed under MIT license: https://github.com/mahkoh/repr-c/tree/master/repc/facade

const std = @import("std");

const Attribute = @import("Attribute.zig");
const Compilation = @import("Compilation.zig");
const LangOpts = @import("LangOpts.zig");
const Node = @import("Tree.zig").Node;
const Parser = @import("Parser.zig");
const Target = @import("Target.zig");
const TypeStore = @import("TypeStore.zig");
const QualType = TypeStore.QualType;
const Type = TypeStore.Type;
const Record = Type.Record;
const Field = Record.Field;
const RecordLayout = Type.Record.Layout;
const FieldLayout = Type.Record.Field.Layout;

const BITS_PER_BYTE = 8;

const OngoingBitfield = struct {
    size_bits: u64,
    unused_size_bits: u64,
};

pub const Error = error{Overflow};

fn alignForward(addr: u64, alignment: u64) !u64 {
    const forward_addr = try std.math.add(u64, addr, alignment - 1);
    return std.mem.alignBackward(u64, forward_addr, alignment);
}

const SysVContext = struct {
    /// Does the record have an __attribute__((packed)) annotation.
    attr_packed: bool,
    /// The value of #pragma pack(N) at the type level if any.
    max_field_align_bits: ?u64,
    /// The alignment of this record.
    aligned_bits: u32,
    is_union: bool,
    /// The size of the record. This might not be a multiple of 8 if the record contains bit-fields.
    /// For structs, this is also the offset of the first bit after the last field.
    size_bits: u64,
    /// non-null if the previous field was a non-zero-sized bit-field. Only used by MinGW.
    ongoing_bitfield: ?OngoingBitfield,
    /// kova: the most `size_bits` was, which `:0` on MinGW can take back.
    most_bits: u64 = 0,

    /// kova: whose rules for bit-fields hold: `comp.langopts.emulate`, or the other's for `twin`.
    emulate: LangOpts.Compiler,

    comp: *const Compilation,
    am: *const Attribute.Map,

    /// kova: the other compiler's layout of the same record, for `Layout.disputed`.
    fn twin(self: SysVContext) SysVContext {
        var other = self;
        other.emulate = if (self.emulate == .gcc) .clang else .gcc;
        return other;
    }

    /// kova: whether `other` puts a bit-field at another place, `field.layout` being `self`'s.
    fn layoutFields(self: *SysVContext, other: ?*SysVContext, fields: []Type.Record.Field) !bool {
        var disputed = false;
        for (fields) |*field| {
            if (field.qt.isInvalid()) continue;
            const type_layout = computeLayout(field.qt, self.comp);

            if (field.bit_width.unpack()) |bit_width| {
                field.layout = if (self.comp.target.isMinGW())
                    try self.layoutBitFieldMs(type_layout.size_bits, field, bit_width)
                else
                    try self.layoutBitField(type_layout, field, bit_width);
            } else {
                field.layout = try self.layoutRegularField(type_layout, field);
            }
            if (other) |o| {
                if (field.bit_width.unpack()) |bit_width| {
                    const there = try o.layoutBitField(type_layout, field, bit_width);
                    disputed = disputed or (bit_width != 0 and there.offset_bits != field.layout.offset_bits);
                } else _ = try o.layoutRegularField(type_layout, field);
            }
        }
        return disputed;
    }

    /// kova: a bit-field on MinGW, as Clang 23 lays one out with `-mms-bitfields`, its default there: a
    /// whole unit of the declared type, parcelled out to the fields after it whose types have its size.
    fn layoutBitFieldMs(
        self: *SysVContext,
        unit_bits: u64,
        field: *const Field,
        width: u64,
    ) !FieldLayout {
        // Only the width counts in a union, not even an alignment of the field.
        if (self.is_union) {
            self.size_bits = @max(self.size_bits, if (width == 0) BITS_PER_BYTE else unit_bits);
            return .{ .offset_bits = 0, .size_bits = width };
        }
        // One of no width does nothing but after another bit-field. `packed` has no say over one, nor
        // under a `#pragma pack`.
        const is_packed = self.attr_packed or self.am.hasAttribute(field.field_decl, .@"packed");
        var align_bits: u64 = if (width == 0)
            (if (self.ongoing_bitfield == null) 1 else unit_bits)
        else
            (if (is_packed and self.max_field_align_bits == null) 1 else unit_bits);
        if (self.am.requestedAlignment(field.field_decl, self.comp)) |anno| {
            align_bits = @max(align_bits, @as(u64, anno) * BITS_PER_BYTE);
        }
        if (width != 0) if (self.max_field_align_bits) |max_bits| {
            align_bits = @min(align_bits, max_bits);
        };
        self.aligned_bits = @max(self.aligned_bits, @as(u32, @intCast(align_bits)));
        if (self.ongoing_bitfield) |*unit| {
            if (unit.size_bits == unit_bits and width <= unit.unused_size_bits) {
                const offset_bits = self.size_bits - unit.unused_size_bits;
                if (width != 0) {
                    unit.unused_size_bits -= width;
                    return .{ .offset_bits = offset_bits, .size_bits = width };
                }
                // `:0` ends the unit at its next boundary, which `#pragma pack` can put inside it.
                self.most_bits = @max(self.most_bits, self.size_bits);
                self.size_bits = offset_bits;
            }
        }
        const offset_bits = try alignForward(self.size_bits, align_bits);
        self.size_bits = offset_bits;
        self.ongoing_bitfield = null;
        if (width != 0) {
            self.size_bits = try std.math.add(u64, offset_bits, unit_bits);
            self.ongoing_bitfield = .{ .size_bits = unit_bits, .unused_size_bits = unit_bits - width };
        }
        return .{ .offset_bits = offset_bits, .size_bits = width };
    }

    fn layoutRegularField(
        self: *SysVContext,
        fld_layout: RecordLayout,
        field: *const Record.Field,
    ) !FieldLayout {
        var fld_align_bits = fld_layout.field_alignment_bits;

        // kova: on MinGW a number is aligned to its size at least, whatever its typedef asks.
        if (self.comp.target.isMinGW()) {
            self.ongoing_bitfield = null;
            fld_align_bits = @max(fld_align_bits, scalarBits(field.qt, self.comp));
        }

        // If the struct or the field is packed, then the alignment of the underlying type is
        // ignored. See test case 0084.
        if (self.attr_packed or self.am.hasAttribute(field.field_decl, .@"packed")) {
            fld_align_bits = BITS_PER_BYTE;
        }

        // The field alignment can be increased by __attribute__((aligned)) annotations on the
        // field. See test case 0085.
        if (self.am.requestedAlignment(field.field_decl, self.comp)) |anno| {
            fld_align_bits = @max(fld_align_bits, @as(u32, anno) * BITS_PER_BYTE);
        }

        // #pragma pack takes precedence over all other attributes. See test cases 0084 and
        // 0085.
        if (self.max_field_align_bits) |req_bits| {
            fld_align_bits = @intCast(@min(fld_align_bits, req_bits));
        }

        // A struct field starts at the next offset in the struct that is properly
        // aligned with respect to the start of the struct.
        const offset_bits = if (self.is_union) 0 else try alignForward(self.size_bits, fld_align_bits);
        const size_bits = fld_layout.size_bits;

        // The alignment of a record is the maximum of its field alignments. See test cases
        // 0084, 0085, 0086.
        self.size_bits = @max(self.size_bits, try std.math.add(u64, offset_bits, size_bits));
        self.aligned_bits = @max(self.aligned_bits, fld_align_bits);

        return .{
            .offset_bits = offset_bits,
            .size_bits = size_bits,
        };
    }

    fn layoutBitField(
        self: *SysVContext,
        fld_layout: RecordLayout,
        field: *const Record.Field,
        bit_width: u64,
    ) !FieldLayout {
        const is_named = field.name_tok != 0;
        const ty_size_bits = fld_layout.size_bits;
        var ty_fld_algn_bits: u32 = fld_layout.field_alignment_bits;
        const target = &self.comp.target;

        if (bit_width > 0) {
            std.debug.assert(bit_width <= ty_size_bits); // Checked in parser
            // Some targets ignore the alignment of the underlying type when laying out
            // non-zero-sized bit-fields. See test case 0072. On such targets, bit-fields never
            // cross a storage boundary. See test case 0081.
            if (target.ignoreNonZeroSizedBitfieldTypeAlignment()) {
                ty_fld_algn_bits = 1;
            }
        } else {
            // Some targets ignore the alignment of the underlying type when laying out
            // zero-sized bit-fields. See test case 0073.
            if (target.ignoreZeroSizedBitfieldTypeAlignment()) {
                ty_fld_algn_bits = 1;
            }
            // Some targets have a minimum alignment of zero-sized bit-fields. See test case
            // 0074.
            if (target.minZeroWidthBitfieldAlignment()) |target_align| {
                ty_fld_algn_bits = @max(ty_fld_algn_bits, target_align);
            }
        }

        // __attribute__((packed)) on the record is identical to __attribute__((packed)) on each
        // field. See test case 0067.
        const attr_packed = self.attr_packed or self.am.hasAttribute(field.field_decl, .@"packed");
        const has_packing_annotation = attr_packed or self.max_field_align_bits != null;

        const annotation_alignment = if (self.am.requestedAlignment(field.field_decl, self.comp)) |anno| @as(u32, anno) * BITS_PER_BYTE else 1;

        const first_unused_bit: u64 = if (self.is_union) 0 else self.size_bits;
        var field_align_bits: u64 = 1;
        const emulate = self.emulate;

        if (bit_width == 0) {
            field_align_bits = @max(ty_fld_algn_bits, annotation_alignment);
        } else if (emulate == .gcc) {
            // On GCC, the field alignment is at least the alignment requested by annotations
            // except as restricted by #pragma pack. See test case 0083.
            field_align_bits = annotation_alignment;
            if (self.max_field_align_bits) |max_bits| {
                field_align_bits = @min(annotation_alignment, max_bits);
            }

            // On GCC, if there are no packing annotations and
            // - the field would otherwise start at an offset such that it would cross a
            //   storage boundary or
            // - the alignment of the type is larger than its size,
            // then it is aligned to the type's field alignment. See test case 0083.
            if (!has_packing_annotation) {
                const start_bit = try alignForward(first_unused_bit, field_align_bits);

                const does_field_cross_boundary = start_bit % ty_fld_algn_bits + bit_width > ty_size_bits;

                if (ty_fld_algn_bits > ty_size_bits or does_field_cross_boundary) {
                    field_align_bits = @max(field_align_bits, ty_fld_algn_bits);
                }
            }
        } else {
            std.debug.assert(emulate == .no or emulate == .clang);

            // On Clang, the alignment requested by annotations is not respected if it is
            // larger than the value of #pragma pack. See test case 0083.
            if (annotation_alignment <= self.max_field_align_bits orelse std.math.maxInt(u29)) {
                field_align_bits = @max(field_align_bits, annotation_alignment);
            }
            // On Clang, if there are no packing annotations and the field would cross a
            // storage boundary if it were positioned at the first unused bit in the record,
            // it is aligned to the type's field alignment. See test case 0083.
            if (!has_packing_annotation) {
                const does_field_cross_boundary = first_unused_bit % ty_fld_algn_bits + bit_width > ty_size_bits;

                if (does_field_cross_boundary)
                    field_align_bits = @max(field_align_bits, ty_fld_algn_bits);
            }
        }

        const offset_bits = try alignForward(first_unused_bit, field_align_bits);
        self.size_bits = @max(self.size_bits, try std.math.add(u64, offset_bits, bit_width));

        // Unnamed fields do not contribute to the record alignment except on a few targets.
        // See test case 0079.
        if (is_named or target.unnamedFieldAffectsAlignment()) {
            var inherited_align_bits: u32 = undefined;

            if (bit_width == 0) {
                // If the width is 0, #pragma pack and __attribute__((packed)) are ignored.
                // See test case 0075.
                inherited_align_bits = @max(ty_fld_algn_bits, annotation_alignment);
            } else if (self.max_field_align_bits) |max_align_bits| {
                // Otherwise, if a #pragma pack is in effect, __attribute__((packed)) on the field or
                // record is ignored. See test case 0076.
                inherited_align_bits = @max(ty_fld_algn_bits, annotation_alignment);
                inherited_align_bits = @intCast(@min(inherited_align_bits, max_align_bits));
            } else if (attr_packed) {
                // Otherwise, if the field or the record is packed, the field alignment is 1 bit unless
                // it is explicitly increased with __attribute__((aligned)). See test case 0077.
                inherited_align_bits = annotation_alignment;
            } else {
                // Otherwise, the field alignment is the field alignment of the underlying type unless
                // it is explicitly increased with __attribute__((aligned)). See test case 0078.
                inherited_align_bits = @max(ty_fld_algn_bits, annotation_alignment);
            }
            self.aligned_bits = @max(self.aligned_bits, inherited_align_bits);
        }

        // The SysV call ABI may need even the unnamed field's bit range.
        return .{
            .size_bits = bit_width,
            .offset_bits = offset_bits,
        };
    }
};

/// The size of `qt`'s number, itself or an array's item: 0 for any other type.
fn scalarBits(qt: QualType, comp: *const Compilation) u32 {
    return switch (qt.base(comp).type) {
        .array => |array| scalarBits(array.elem, comp),
        .bool, .int, .float => @intCast(BITS_PER_BYTE * (qt.sizeofOrNull(comp) orelse 0)),
        else => 0,
    };
}

const MsvcContext = struct {
    req_align_bits: u32,
    max_field_align_bits: ?u32,
    /// The alignment of pointers that point to an object of this type. This is greater than or equal
    /// to the required alignment. Once all fields have been laid out, the size of the record will be
    /// rounded up to this value.
    pointer_align_bits: u32,
    /// The alignment of this type when it is used as a record field. This is greater than or equal to
    /// the pointer alignment.
    field_align_bits: u32,
    size_bits: u64,
    ongoing_bitfield: ?OngoingBitfield,
    contains_non_bitfield: bool,
    is_union: bool,

    comp: *const Compilation,
    am: *const Attribute.Map,

    fn init(
        packed_attr: bool,
        requested_align: ?u32,
        is_union: bool,
        comp: *const Compilation,
        am: *const Attribute.Map,
        pragma_pack: ?u8,
    ) MsvcContext {
        var pack_value: ?u32 = null;
        if (packed_attr) {
            // __attribute__((packed)) behaves like #pragma pack(1) in clang. See test case 0056.
            pack_value = BITS_PER_BYTE;
        }
        if (pack_value == null) {
            if (pragma_pack) |pack| {
                pack_value = pack * BITS_PER_BYTE;
            }
        }
        pack_value = msvcPragmaPack(comp, pack_value);
        // The required alignment can be increased by adding a __declspec(align)
        // annotation. See test case 0023.
        const must_align = @as(u32, (requested_align orelse 1)) * BITS_PER_BYTE;
        return .{
            .req_align_bits = must_align,
            .pointer_align_bits = must_align,
            .field_align_bits = must_align,
            .size_bits = 0,
            .max_field_align_bits = pack_value,
            .ongoing_bitfield = null,
            .contains_non_bitfield = false,
            .is_union = is_union,
            .comp = comp,
            .am = am,
        };
    }

    fn layoutField(self: *MsvcContext, fld: *const Field) !FieldLayout {
        const type_layout = computeLayout(fld.qt, self.comp);

        // The required alignment of the field is the maximum of the required alignment of the
        // underlying type and the __declspec(align) annotation on the field itself.
        // See test case 0028.
        var req_align = type_layout.required_alignment_bits;
        if (self.am.requestedAlignment(fld.field_decl, self.comp)) |anno| {
            req_align = @max(@as(u32, anno) * BITS_PER_BYTE, req_align);
        }

        // The required alignment of a record is the maximum of the required alignments of its
        // fields except that the required alignment of bitfields is ignored.
        // See test case 0029.
        if (fld.bit_width == .null) {
            self.req_align_bits = @max(self.req_align_bits, req_align);
        }

        // The offset of the field is based on the field alignment of the underlying type.
        // See test case 0027.
        var fld_align_bits = type_layout.field_alignment_bits;
        if (self.max_field_align_bits) |max_align| {
            fld_align_bits = @min(fld_align_bits, max_align);
        }
        // check the requested alignment of the field type.
        if (fld.qt.requestedAlignment(self.comp)) |type_req_align| {
            fld_align_bits = @max(fld_align_bits, type_req_align * 8);
        }

        if (self.am.hasAttribute(fld.field_decl, .@"packed")) {
            // __attribute__((packed)) on a field is a clang extension. It behaves as if #pragma
            // pack(1) had been applied only to this field. See test case 0057.
            fld_align_bits = BITS_PER_BYTE;
        }
        // __attribute__((packed)) on a field is a clang extension. It behaves as if #pragma
        // pack(1) had been applied only to this field. See test case 0057.
        fld_align_bits = @max(fld_align_bits, req_align);
        if (fld.bit_width.unpack()) |bit_width| {
            return self.layoutBitField(type_layout.size_bits, fld_align_bits, bit_width);
        } else {
            return self.layoutRegularField(type_layout.size_bits, fld_align_bits);
        }
    }

    fn layoutBitField(self: *MsvcContext, ty_size_bits: u64, field_align: u32, bit_width: u32) !FieldLayout {
        if (bit_width == 0) {
            // A zero-sized bit-field that does not follow a non-zero-sized bit-field does not affect
            // the overall layout of the record. Even in a union where the order would otherwise
            // not matter. See test case 0035.
            if (self.ongoing_bitfield) |_| {
                self.ongoing_bitfield = null;
            } else {
                // this field takes 0 space.
                return .{ .offset_bits = self.size_bits, .size_bits = bit_width };
            }
        } else {
            std.debug.assert(bit_width <= ty_size_bits);
            // If there is an ongoing bit-field in a struct whose underlying type has the same size and
            // if there is enough space left to place this bit-field, then this bit-field is placed in
            // the ongoing bit-field and the overall layout of the struct is not affected by this
            // bit-field. See test case 0037.
            if (!self.is_union) {
                if (self.ongoing_bitfield) |*p| {
                    if (p.size_bits == ty_size_bits and p.unused_size_bits >= bit_width) {
                        const offset_bits = self.size_bits - p.unused_size_bits;
                        p.unused_size_bits -= bit_width;
                        return .{ .offset_bits = offset_bits, .size_bits = bit_width };
                    }
                }
            }
            // Otherwise this field is part of a new ongoing bit-field.
            self.ongoing_bitfield = .{ .size_bits = ty_size_bits, .unused_size_bits = ty_size_bits - bit_width };
        }
        const offset_bits = if (!self.is_union) bits: {
            // This is the one place in the layout of a record where the pointer alignment might
            // get assigned a smaller value than the field alignment. This can only happen if
            // the field or the type of the field has a required alignment. Otherwise the value
            // of field_alignment_bits is already bound by max_field_alignment_bits.
            // See test case 0038.
            const p_align = if (self.max_field_align_bits) |max_fld_align|
                @min(max_fld_align, field_align)
            else
                field_align;
            self.pointer_align_bits = @max(self.pointer_align_bits, p_align);
            self.field_align_bits = @max(self.field_align_bits, field_align);

            const offset_bits = try alignForward(self.size_bits, field_align);
            self.size_bits = if (bit_width == 0) offset_bits else offset_bits + ty_size_bits;

            break :bits offset_bits;
        } else bits: {
            // Bit-fields do not affect the alignment of a union. See test case 0041.
            self.size_bits = @max(self.size_bits, ty_size_bits);
            break :bits 0;
        };
        return .{ .offset_bits = offset_bits, .size_bits = bit_width };
    }

    fn layoutRegularField(self: *MsvcContext, size_bits: u64, field_align: u32) !FieldLayout {
        self.contains_non_bitfield = true;
        self.ongoing_bitfield = null;
        // The alignment of the field affects both the pointer alignment and the field
        // alignment of the record. See test case 0032.
        self.pointer_align_bits = @max(self.pointer_align_bits, field_align);
        self.field_align_bits = @max(self.field_align_bits, field_align);
        const offset_bits = switch (self.is_union) {
            true => 0,
            false => try alignForward(self.size_bits, field_align),
        };
        self.size_bits = @max(self.size_bits, offset_bits + size_bits);
        return .{ .offset_bits = offset_bits, .size_bits = size_bits };
    }
    fn handleZeroSizedRecord(self: *MsvcContext) void {
        if (self.is_union) {
            // MSVC does not allow unions without fields.
            // If all fields in a union have size 0, the size of the union is set to
            // - its field alignment if it contains at least one non-bitfield
            // - 4 bytes if it contains only bitfields
            // See test case 0025.
            if (self.contains_non_bitfield) {
                self.size_bits = self.field_align_bits;
            } else {
                self.size_bits = 4 * BITS_PER_BYTE;
            }
        } else {
            // If all fields in a struct have size 0, its size is set to its required alignment
            // but at least to 4 bytes. See test case 0026.
            self.size_bits = @max(self.req_align_bits, 4 * BITS_PER_BYTE);
            self.pointer_align_bits = @intCast(@min(self.pointer_align_bits, self.size_bits));
        }
    }
};

pub fn compute(
    fields: []Type.Record.Field,
    opt_decl: Node.OptIndex,
    is_union: bool,
    comp: *const Compilation,
    am: *const Attribute.Map,
    pragma_pack: ?u8,
) Error!Type.Record.Layout {
    const packed_attr = am.hasAttribute(opt_decl, .@"packed");
    const requested_align = am.requestedAlignment(opt_decl, comp);

    const use_sysv_layout = switch (comp.langopts.emulate) {
        .msvc => false,
        .clang, .no => comp.target.abi != .msvc,
        .gcc => true,
    };

    if (use_sysv_layout) {
        var context: SysVContext = .{
            .attr_packed = packed_attr,
            .max_field_align_bits = if (pragma_pack) |pak| @as(u64, pak) * BITS_PER_BYTE else null,
            // kova: the fields' alignment first, the record's own attribute after them.
            .aligned_bits = BITS_PER_BYTE,
            .is_union = is_union,
            .size_bits = 0,
            .comp = comp,
            .am = am,
            .ongoing_bitfield = null,
            .emulate = comp.langopts.emulate,
        };

        // kova: where a call depends on which eight bytes hold a bit-field, and C may be GCC's or Clang's.
        var other = context.twin();
        const both = comp.target.cpu.arch == .x86_64 and comp.target.os.tag == .linux;
        const disputed = try context.layoutFields(if (both) &other else null, fields);
        const natural_bits = context.aligned_bits;
        context.aligned_bits = @max(natural_bits, (requested_align orelse 1) * BITS_PER_BYTE);

        context.size_bits = try alignForward(@max(context.size_bits, context.most_bits), context.aligned_bits);

        return .{
            .size_bits = context.size_bits,
            .field_alignment_bits = context.aligned_bits,
            .pointer_alignment_bits = context.aligned_bits,
            .required_alignment_bits = BITS_PER_BYTE,
            .natural_alignment_bits = natural_bits,
            .disputed = @intFromBool(disputed and context.size_bits <= 128),
        };
    } else {
        var context = MsvcContext.init(packed_attr, requested_align, is_union, comp, am, pragma_pack);
        for (fields) |*field| {
            if (field.qt.isInvalid()) continue;
            field.layout = try context.layoutField(field);
        }
        if (context.size_bits == 0) {
            // As an extension, MSVC allows records that only contain zero-sized bitfields and empty
            // arrays. Such records would be zero-sized but this case is handled here separately to
            // ensure that there are no zero-sized records.
            context.handleZeroSizedRecord();
        }
        context.size_bits = try alignForward(context.size_bits, context.pointer_align_bits);
        return .{
            .size_bits = context.size_bits,
            .field_alignment_bits = context.field_align_bits,
            .pointer_alignment_bits = context.pointer_align_bits,
            .required_alignment_bits = context.req_align_bits,
            .natural_alignment_bits = context.field_align_bits,
        };
    }
}

fn computeLayout(qt: QualType, comp: *const Compilation) RecordLayout {
    const requested = BITS_PER_BYTE * (if (comp.langopts.emulate == .msvc)
        msvcRequiredAlignment(qt, comp) orelse 0
    else
        qt.requestedAlignment(comp) orelse 0);
    switch (qt.base(comp).type) {
        .@"struct", .@"union" => |record| {
            return .{
                .size_bits = record.layout.?.size_bits,
                .pointer_alignment_bits = @max(requested, record.layout.?.pointer_alignment_bits),
                .field_alignment_bits = @max(requested, record.layout.?.field_alignment_bits),
                .required_alignment_bits = @max(requested, record.layout.?.required_alignment_bits),
                .natural_alignment_bits = record.layout.?.natural_alignment_bits,
            };
        },
        else => {
            const type_align = qt.alignof(comp) * BITS_PER_BYTE;
            return .{
                .size_bits = BITS_PER_BYTE * (qt.sizeofOrNull(comp) orelse 0),
                .pointer_alignment_bits = type_align,
                .field_alignment_bits = type_align,
                .required_alignment_bits = @max(requested, BITS_PER_BYTE),
                .natural_alignment_bits = type_align,
            };
        },
    }
}

fn msvcRequiredAlignment(qt: QualType, comp: *const Compilation) ?u32 {
    const child = switch (qt.type(comp)) {
        .array => |array| msvcRequiredAlignment(array.elem, comp),
        .typedef => |typedef| msvcRequiredAlignment(typedef.base, comp),
        .typeof => |typeof| msvcRequiredAlignment(typeof.base, comp),
        .@"struct", .@"union" => |record| if (record.layout) |layout|
            layout.required_alignment_bits / BITS_PER_BYTE
        else
            null,
        else => null,
    };
    return if (qt.requestedAlignment(comp)) |own|
        if (child) |child_alignment| @max(own, child_alignment) else own
    else
        child;
}

// The effect of #pragma pack(N) depends on the target.
//
// x86: By default, there is no maximum field alignment. N={1,2,4} set the maximum field
//      alignment to that value. All other N activate the default.
// x64: By default, there is no maximum field alignment. N={1,2,4,8} set the maximum field
//      alignment to that value. All other N activate the default.
// arm: By default, the maximum field alignment is 8. N={1,2,4,8,16} set the maximum field
//      alignment to that value. All other N activate the default.
// arm64: By default, the maximum field alignment is 8. N={1,2,4,8} set the maximum field
//        alignment to that value. N=16 disables the maximum field alignment. All other N
//        activate the default.
//
// See test case 0020.
pub fn msvcPragmaPack(comp: *const Compilation, pack: ?u32) ?u32 {
    return switch (pack orelse 0) {
        8, 16, 32 => pack,
        64 => if (comp.target.cpu.arch == .x86) null else pack,
        128 => if (comp.target.cpu.arch == .thumb) pack else null,
        else => {
            return switch (comp.target.cpu.arch) {
                .thumb, .aarch64 => 64,
                else => null,
            };
        },
    };
}
