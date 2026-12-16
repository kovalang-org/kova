# moves

Bodies that move a record the file declares, one that implements `std::Cleanup` and has no copy, between locals with `own`, through assignments that give a moved local a new value, out of the blocks of an `if` (on one path, on every path, on a path that returns) and into a `return`. Their facts clear a local's flag where its value is taken, drop the old value before an assignment installs the new one, and set the flag only where the value is the destination's own. A body that leaves the slice after a move inside an `if` is followed by one whose check must start from a clean state.
