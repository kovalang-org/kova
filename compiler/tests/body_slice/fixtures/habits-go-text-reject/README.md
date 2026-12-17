# Go-style string calls

The checker compares direct search, trim, cut, replace, repeat and count diagnostics with Zig. It also compares edits for escaped byte literals, whole search tests and a search from an offset. Wrong arities, empty or mistyped count parts and marked arguments cover advice without edits. Unknown arguments must report before the call habit. A counted `replace` offers advice, not an edit. A cutset trim offers advice while a suffix trim gets an edit. Join, case conversion and a nested format call keep their own diagnostics.
