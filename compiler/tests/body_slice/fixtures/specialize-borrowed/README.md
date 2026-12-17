# Borrowed witness-backed instances

`read_pair<T: Reading>` uses its constraint two ways: it erases `first` to a read-only `Reading` view and resolves `second.read()` to the concrete implementation. The concrete ABI marks `Wide`, but not `Small`, as passed by address. Both keep the template's read-view facts and get a separate sparse type overlay.

The receipt discovers both instances without a root, then reaches them from `main`. It requires revalidation and publication at the original slots. Both full concrete function rows, including call and table slots, formal transport and fact overlays, must match Zig by concrete key. The ordered witness tables (including their method slots), concrete function slots, and discovery and publication tapes must also match. Changing reach, an overlay type, an argument key, a table slot or a call slot fails the comparison. Native graph coverage for these concrete bodies is separate.
