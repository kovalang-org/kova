# Run copies

The checked trees and sealed facts cover overlapping runs, fixed arrays, array literals and bytes of a string. Each copy evaluates its source before its destination and bounds. A length mismatch with a slice source is left to run time, even when both ranges are constant. The byte slice's implicit `std::Equality` instance and core lowering of copy statements are outside this comparison.

The receipt flips a checked copy's inclusive bit and requires the row to differ.
