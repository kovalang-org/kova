# Control flow, tests and reach

Use this area for `match-*`, loop and iterator fixtures, and the reach and test-root controls. The graph comparer counts iterator pass continuations separately from the enclosing body.

After body checking, the witness walk computes reach from entry points and checked bodies in specialization order, following cleanup hooks of held types. If a body is outside the slice, the walk takes that body's checked tree as input, never its reach bit or table words. Function rows whose reach walk needed those inputs have a separate tally. Fixtures with `independent = true` require every local body without assistance and check that changing a target’s reach bit makes its row differ.

Standalone `try stdout::print` calls use the installed signature. Reach follows the checked calls in the interpolation, including calls that are the only use of a helper. The entry body's interpolation and ordinary `try` transport are not sealed; unported concrete std instances remain explicit keyed skips.

The unused-function check runs only on a complete, error-free check, not a partial test selection. A call from a test or another function counts as a use even if its caller is unreached. Startup counts as used separately from emission roots, which follow the check request.

Reach is also reported as unverified per row when a test root is outside the body slice. A test command fixture checks that its private helper, called only by the test, has a reached function row and a lowered graph.

`flip-reach INPUT FUNCTION OUTPUT` changes a single recorded reach bit and repairs its row checksum so the checked-row comparison, not the image reader, can reject it.
