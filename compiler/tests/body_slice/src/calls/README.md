# Calls, generics and witnesses

Use this area for `calls*`, `members*`, `operators*`, `interfaces*`, `twins*`, `fn-pointer*` and `generic-*` fixtures. Mutable-call and borrowed-result expectations live with the [ownership fixtures](../ownership/README.md).

Some compared bytes are not the port's own results. A call target's slot is its declaration position after the prefix functions.

A diagnostic-only generic instance matches by its declaration identity, since it has no executable body key. Both template and instance reach are compared even when their full body rows are outside the slice.

An interface's dispatch rows are compared by declaration identity instead of body key. An ordinary function and its writable twin share a span but have distinct body-key roles.

`generic-step-budget` checks that the first initializer still holds a checked add. Its diagnostic receipt checks the next step separately.

[`operators-declare-reject`](../../fixtures/operators-declare-reject/) checks the declaration pass's ordered diagnostics and shows which operator the diagnostic body check finds.

[`operators-constant`](../../fixtures/operators-constant/) requires an independently checked body and facts. [`operators-constant-reject`](../../fixtures/operators-constant-reject/) compares every diagnostic and edit, including those that precede operator selection or prevent the constant-call error.

[`operators-generic`](../../fixtures/operators-generic/) compares written scopes, inferred concrete targets and return-type insertions. [`operators-generic-reject`](../../fixtures/operators-generic-reject/) compares the full ordered refusal, including a header edit and competing call failures. Resolved signature types and alias targets are inputs; the operator scope and inferred type arguments are not.
