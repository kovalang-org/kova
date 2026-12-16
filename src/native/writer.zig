//! Select the written image builder for a machine.
const machine = @import("machine.zig");
const Machine = machine.Machine;
const FileWriter = machine.FileWriter;

pub fn fileWriter(t: Machine) FileWriter {
    return switch (t.target.objectFormat()) {
        .elf => @import("elf.zig").write,
        .macho => @import("macho.zig").write,
        .coff => unreachable,
    };
}

/// How the file writer lays out the image: its segments, and whether a name no input
/// defines is imported.
pub fn fileFormat(t: Machine) @import("static_layout.zig").Format {
    return switch (t.target.objectFormat()) {
        .elf => @import("elf.zig").format,
        .macho => @import("macho.zig").format,
        .coff => unreachable,
    };
}
