# statements-reject

Each body has one error, and a refused build's second check reports them all: a local that shadows a parameter, an assignment to a `let` and to a parameter, a name used after its block ended, Go's `:=`, `let _`, a name not in `snake_case`, a misspelled constant after an assignment, an assignment to a constant and to a name never declared, and a missing `return`.
