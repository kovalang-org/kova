# items-reject

Each body has one error in a loop over items: a loop over an integer (whose fix counts with a range) and over a `bool`; the item and its index in the wrong order (with the edit that swaps them), two names that both read as an index (and again where the fix's `x` is taken), an index after `_` (the edit loops over the indices alone), `_` for the index, `_` for the item (the edit counts with a range), an item read after its loop, an item that shadows a parameter, and a function that ends after a loop over items without its `return`.
