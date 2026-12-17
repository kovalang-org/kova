# Concurrency and effects

Use this area for `tasks*`, `taskgroup-*`, `task-branch-flow*` and `try-spawn*`. A `task:<site>:<callback>` graph variant is a generated task wrapper, not the enclosing body's graph.

`try-spawn` requires the `main` row comparison to reject a changed group-error expression tag at byte 8. `try-spawn-reject` requires at least one compared checker error, apart from parser diagnostics.

`taskgroup-exits` also requires comparisons to reject changed direct return, break and continue statements. `taskgroup-exits-reject` changes each required diagnostic kind in turn and checks that the diagnostic comparison rejects it.

`task-branch-flow` removes delayed writes and read-only task arguments in its checked-row controls. `task-branch-flow-reject` compares all seven ordered diagnostics per check and changes each fix in turn.
