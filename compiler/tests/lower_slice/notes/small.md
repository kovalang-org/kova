`input/optionals.kova` requires five Plan-admitted graph matches in each mode: tagged scalar defaults, narrowing, optional inequality, string presence, and checked conversion. `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/optionals.kova conversion OPTIONALS_DEV_ONE OPTIONALS_RELEASE_ONE` deletes the named row and its frame together; both receipts must still refuse the missing witness.

`input/string_compare.kova` requires graph matches in development and release for dynamic string equality, inequality and order, empty and short literal comparison, and `match` dispatch. The match covers an empty pattern, multiple keys in one arm, the same byte length across arms, overlapping inline loads, a long tail compared by the runtime, and a wildcard. Development also requires comparing a borrowed `String` installed by a slice loop; that witness's release signature passes a home in lanes. `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/string_compare.kova NAME CAPTURE...` removes the witness's TSV row and binary frame together; the receipt must still refuse.

`input/slice_count.kova` requires the instantiated `Slice<u16>.len` body in development and release. `input/transport.kova` requires rewriting a two-lane result (`make`), a two-lane input (`total`), and calls to both without changing the caller's own ABI (`relay`). `input/transport_display.kova` requires rewriting a generated display's call to a written formatter. Run the paired deletion control on each witness:

```sh
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness lib/std/slice.kova len COUNT_DEV_ONE COUNT_RELEASE_ONE
for name in make total relay; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness compiler/tests/lower_slice/input/transport.kova "$name" TRANSPORT_RELEASE_ONE
done
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - 'core display/text.value.20:NA0:11:WindowError0:' TRANSPORT_DISPLAY_RELEASE_ONE
```

`input/projections.kova` requires six graph matches in development and release: a read and an action-free store through a box, a borrowed literal that installs non-owning `String` items, a nested indexed store into a padded record, a compound update that rechecks its destination without reevaluating its indices, and a descriptor-backed slice store. Box allocation and projected replacements requiring drop or rebuild are not lowered here. Remove each witness's TSV row and binary frame together; each capture must refuse:

```sh
for name in boxed_read boxed_write borrowed_literal indexed_store indexed_update slice_store; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness input/projections.kova "$name" PROJECTIONS_DEV_ONE PROJECTIONS_RELEASE_ONE
done
```

`input/slices.kova` requires graph matches for `List<u16>` slices with dynamic inclusive bounds, an omitted start and an omitted end, each followed by a checked item read. `python3 compiler/tests/lower_slice/slice_runtime.py CAPTURE/plain/product-0 ...` exercises the Zig-built fixtures: the three item values, a reversed range, an inclusive end at the length, and the out-of-range panic winning when both checks would fail.

`input/callables.kova` requires the code-and-context ABI for anonymous and forwarded callbacks, bare and scoped indirect calls, scalar captures, and the generated dynamic and named adapters. `bare` loads its callee before evaluating a direct call that returns a record in lanes in release; both call forms must survive the same transport rewrite. Written closure bodies are matched by their source identity. `closure/captured`, for instance, names the lexical body inside `captured`, not the body that creates it. Run the paired deletion controls on both captures:

```sh
source=compiler/tests/lower_slice/input/callables.kova
for name in main increment apply forward lexical captured named bare dynamic adapted pair closure/lexical closure/captured; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$name" CALLABLES_DEV_ONE CALLABLES_RELEASE_ONE
done
for symbol in 'd26:F1:R6:borrow2:B3:u32B3:u32' 'a57:F2:R3:own6:borrow3:F1:R6:borrow2:B3:u32B3:u32B3:u32B3:u32.FA0:N5:apply'; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - "core closure/$symbol" CALLABLES_DEV_ONE CALLABLES_RELEASE_ONE
done
```

`input/captures.kova` requires both sides of each capture: a detached record snapshot, a borrow of an owning record in its original home, a borrow through a writable formal's backing address, a forwarded `String` descriptor cell, and a scalar snapshot from a writable place. The caller writes through the formal before and after the callback; the callback reads it. The captured record drops on the early return or, after the borrow ends, moves and drops under its new binding. Run each paired deletion in development and release:

```sh
source=compiler/tests/lower_slice/input/captures.kova
for name in snapshot_pair capture_owner capture_place capture_descriptor snapshot_place; do
  for witness in "$name" "closure/$name"; do
    controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$witness" CAPTURES_DEV_ONE CAPTURES_RELEASE_ONE
  done
done
```

The sort callback in `bench/loc/kova` also checks that the lexical entry reserves the pointer-sized inherited task-group binding even though it captures nothing. Its control is `controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness bench/loc/kova/src/main.kova closure/collect LOC_DEV_ONE`.

`input/callable_homes.kova` requires bare and scoped calls with hidden result homes, a lexical body returning through its offered home, and a dynamic adapter forwarding that home before its operands. The indirect operand cases pass a 40-byte copy, an existing List backing, and two owned homes. A named adapter borrows the List backing and installs a non-owning String descriptor, then drops the offered owners in reverse order after calling the target. The optional adapter selects the offered array's payload address or null from its tag; the target's nullable-formal body is not part of this witness. Each required row refuses paired deletion in both build modes:

```sh
source=compiler/tests/lower_slice/input/callable_homes.kova
for name in bare_home scoped_home lexical_home dynamic_home closure/lexical_home copy_operand borrow_operand owner_operand optional_value; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$name" HOMES_DEV_ONE HOMES_RELEASE_ONE
done
for name in \
  'd34:F1:R6:borrow2:B3:u64NA0:6:Bundle0:' \
  'd43:F2:R6:borrow6:borrow3:A5:B3:u64B3:u64B3:u64' \
  'd41:F1:R6:borrow2:NS3:std4:List1:B3:u64B3:u64' \
  'd52:F2:R3:own3:own3:NS3:std4:List1:B3:u64B6:stringB3:u64' \
  'a52:F2:R3:own3:own3:NS3:std4:List1:B3:u64B6:stringB3:u64.FA0:N8:measured' \
  'a30:F1:R6:borrow2:?A3:B2:u8B4:bool.I21:FA0:N13:optional_head1:A3:B2:u8'; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - "core closure/$name" HOMES_DEV_ONE HOMES_RELEASE_ONE
done
```

`input/callable_record_abi.kova` passes 8-, 40- and 72-byte records in detached homes and an 8-byte record containing an array by its original address. It also binds a wide owning result of an indirect call without adopting the caller's temporary, and forwards a `String` owner through an adapter that drops only the borrowed List. The three required rows must survive replay with no recorded Plan rows and refuse paired deletion in both modes:

```sh
source=compiler/tests/lower_slice/input/callable_record_abi.kova
for name in record_operands bind_indirect_owner; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$name" RECORDS_DEV_ONE RECORDS_RELEASE_ONE
done
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - \
  'core closure/a54:F2:R3:own3:own3:NS3:std4:List1:B2:u8B6:stringB6:string.FA0:N11:consume_one' RECORDS_DEV_ONE RECORDS_RELEASE_ONE
```

`input/callable_hash.kova` requires comparing both sides of a capture-free callback over a record. The lexical body hashes the projected key through the planned integer helper; `signed_key` verifies widening a signed lane before calling that same helper. `visit` calls the callback through its scoped prototype. Run the graph deletion control for each named witness in development and release:

```sh
source=compiler/tests/lower_slice/input/callable_hash.kova
for name in rebuild_key closure/rebuild_key signed_key visit; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$name" HASH_DEV_ONE HASH_RELEASE_ONE
done
```

`input/callable_views.kova` requires fresh record view homes for a direct and an indirect call from `call_view`. The record contains a nested String owner, an optional String descriptor, a tagged scalar and an aligned plain record. `call_item` binds an indexed item as a detached view before passing it on, so both the binding and the argument must use field-wise installation. The named adapter borrows the offered record into a separate home, clearing the capacities of its nonoptional String fields. It drops the offered record after the call, not the view. `bare_owner` and `call_owner` check the bare and scoped paths that deliver the original owner. The required rows compare without recorded Plan rows and refuse paired deletion in both modes:

```sh
source=compiler/tests/lower_slice/input/callable_views.kova
for name in call_view call_item call_owner bare_owner; do
  controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness "$source" "$name" VIEWS_DEV_ONE VIEWS_RELEASE_ONE
done
controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness - \
  'core closure/a34:F1:R3:own2:NA0:7:Message0:B5:usize.FA0:MA0:7:Message7:inspect' VIEWS_DEV_ONE VIEWS_RELEASE_ONE
```
