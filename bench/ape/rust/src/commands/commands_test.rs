use super::{EXIT_CONFLICT, EXIT_USAGE, fail};

#[test]
fn report() {
    for (err, msg, code) in [
        (
            fail(EXIT_CONFLICT, "taken: worktree /x".to_string()),
            "taken: worktree /x",
            EXIT_CONFLICT,
        ),
        (
            "git worktree add: fatal: x\nhint: y\n  \nhint: z\n".into(),
            "git worktree add: fatal: x; hint: y; hint: z",
            EXIT_USAGE,
        ),
        (
            fail(EXIT_CONFLICT, "a\r\nb".to_string()),
            "a; b",
            EXIT_CONFLICT,
        ),
    ] {
        assert_eq!(
            super::report(&err),
            (msg.to_string(), code),
            "report({err:?})"
        );
    }
}
