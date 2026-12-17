# twins

Each `#also_mut` method on a plain record is checked twice. `through` calls `number` in a condition and on a return path; only the call on the writable body's return path selects the writable `number` slot. `spin` never returns, but its signature still declares a place in the writable half. Each pair shares a source span and has two distinct checked-image body keys, one with role `writable`.

`main` exercises both returning paths in the recorded build but is outside the body slice. The receipt requires sealed facts for the read-only `Cell.number` and `Cell.spin` and checks the writable trees with an explicit fact refusal under each `Cell->…` name. Calls borrowing a result also remain unsealed; the fixture does not compare lowered graphs. Writable assignments through a call, explicit `->` outside a twin's return path, optional and error results, and iterator twins are not checked here.
