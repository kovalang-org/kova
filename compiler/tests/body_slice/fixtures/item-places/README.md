# Indexed stores and reads

`arrays` writes a scalar through a record's array field. `items` writes through a `List`. Both call the same cursor helpers in their subscripts and values: either store evaluates its subscript once, before the value. The frozen Zig compiler still takes the value of the plain store first, so its recording of `arrays` and `items` differs there on purpose. Compare the checked paths, ordered occurrences and store boundaries on independently reached bodies. Changing either store's operator or removing its path must fail the checked-row comparison.

The entry reaches both targets, but its writable List argument has unported storage facts. The receipt keys that omission and the unported concrete std demands by their source identities. It does not compare their graphs.
