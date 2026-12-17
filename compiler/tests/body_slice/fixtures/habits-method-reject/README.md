Method habits on `List` and slices, and the `.then` continuation spelling on a local record. Compare the words, whole-call edits, and a method-head edit that keeps its arguments. An unknown argument precedes the habit that checks it, but is not reported for a spelling-only row. A field or a real method named `then` keeps its ordinary meaning.

The typed search body is refused because its fix depends on the checked argument and how the result is used. Only the diagnostics and edits inside that body's span are excluded.

Controls cover a declared and an interface method, an installed slice method called directly and through a list, a nested empty check, an anonymous filter (not checked without a parameter), a callback read that `resize_with` must reject, and shortening advice for a nonzero splice. The filter used as a value advises a clone.
