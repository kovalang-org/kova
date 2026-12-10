//! Where a bug in kova is reported, and the words every message about one ends with.
//! The URL is written here alone; `docs/cli.md` repeats it, checked by `doc_topics.zig`.

pub const url = "https://github.com/kovalang-org/kova/issues";

/// What a message about a bug in kova says of it: that it is one, and where to report it.
pub const report = "this is a bug in kova: please report it at " ++ url;

/// What a report needs where the message names no source: as a decline or a crash.
pub const what_to_send = " with the source, the command and what `kova version` prints";

/// The line a crash of the compiler writes before Zig's message and trace (`main.zig`).
pub fn crashLine(comptime version: []const u8) []const u8 {
    return "kova " ++ version ++ " crashed, which is a bug: please report it at " ++ url ++ what_to_send ++ "\n";
}
