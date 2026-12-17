# Concurrency and effects

Use this area for `tasks*`, `taskgroup-*`, `task-branch-flow*`, `task-loop-*`, `spawn-arg-transport*` and `try-spawn*`. A `task:<site>:<callback>` graph variant is a generated task wrapper, not the enclosing body's graph.

`try-spawn` requires the `main` row comparison to reject a changed group-error expression tag at byte 8. `try-spawn-reject` requires at least one compared checker error, apart from parser diagnostics.

`taskgroup-exits` also requires comparisons to reject changed direct return, break and continue statements. `taskgroup-exits-reject` changes each required diagnostic kind in turn and checks that the diagnostic comparison rejects it.

`task-branch-flow` and `task-loop-flow` remove delayed writes, change compound writes to plain assignments, and remove read-only task arguments in their checked-row controls. Their refusal fixtures compare all seven branch and seven loop diagnostics per check, changing each fix in turn. `task-loop-write-boundary` separately requires named skips for unsupported compound writes.

`spawn-arg-transport*` requires comparison of the task argument trees, ownership and capability flags, and ordered transport refusals. These rows do not require task fact sealing.
