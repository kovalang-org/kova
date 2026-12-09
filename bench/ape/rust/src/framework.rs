//! The files ape writes into a project, embedded in the binary.

/// VERSION is ape's version, written into _FRAMEWORK.md's first line.
pub const VERSION: &str = "v0.6.0";

const FRAMEWORK_MD: &str = include_str!("../framework/_FRAMEWORK.md");

pub const PROJECT_MD: &str = include_str!("../framework/templates/PROJECT.md");
pub const DECISIONS_MD: &str = include_str!("../framework/templates/DECISIONS.md");
pub const SETUP_TASK: &str = include_str!("../framework/templates/setup-task.md");
pub const AGENTS_POINTER: &str = include_str!("../framework/templates/agents-pointer.md");

/// framework_md is _FRAMEWORK.md as ape init writes it.
pub fn framework_md() -> String {
    FRAMEWORK_MD.replace("{{VERSION}}", VERSION)
}
