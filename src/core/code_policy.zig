//! Cost and copy rules shared by optimisation and native lowering.

/// A block's weight: 8 per loop level, up to 20 levels.
pub fn weight(depth: u16) u64 {
    // `@min` with 20 is a `u5`, too narrow for the shift.
    const levels: u6 = @min(depth, 20);
    return @as(u64, 1) << 3 * levels;
}

/// The longest copy `copy` makes inline: one 16-byte chunk per XMM register.
pub const inline_copy_bytes = 16 * 16;

pub fn inlineBulkCopy(bytes: u32) bool {
    return bytes >= 16 and bytes <= inline_copy_bytes;
}

/// In an uninstrumented graph, these fixed copies need no native call.
/// Word-copy selection also fits within the inline bulk range.
pub fn copyNeedsCall(bytes: u32) bool {
    return bytes != 0 and !inlineBulkCopy(bytes);
}

/// Most bytes a built copy writes as zero word stores.
pub const max_zeros = 512;
