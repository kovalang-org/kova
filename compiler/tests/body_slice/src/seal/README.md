# Fact sealing

Use this area for fact targets such as `seal-calls` and `iterator-drop-facts`. Put required packets (`fact_targets`) and required first sealing refusals (`fact_refusals`) in the fixture's own `fixture.toml`. Every required packet must reject a changed fact template. A required refusal counts only after its checked tree matches, and must reject a changed reason.

A fact packet's slot is computed from its declaration position after the prefix functions. The row writer spells the declaration's identity by the existing compiler's rules, and writes the fields this slice does not model as these bodies have them: declaration flags other than the record a function is attached to and whether it is declared on a value, local flags other than `mutable`, `by_ref`, `read_only`, `own`, `callback` and `group`, and expression intents. A wrong rule or constant still shows as a difference, but for fields taken from the recording, agreement checks the writer, not the checker. A port that computes one of these fields writes its own value.

A checked body with an unported fact form (for example a `taskgroup` or a call reserving a borrowed result) is published without facts. The receipt reports the first such form by body key and counts the tree separately, not as an equal sealed row.
