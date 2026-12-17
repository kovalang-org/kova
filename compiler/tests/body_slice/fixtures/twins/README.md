# twins

Each `#also_mut` method on a plain record is checked twice. `through` calls `number` in a condition and on a return path; only the call on the writable body's return path selects the writable `number` slot. `spin` never returns, but its signature still declares a place in the writable half. Each pair shares a source span and has two distinct checked-image body keys, one with role `writable`.

The receipt requires sealed packets for all six method bodies, including the writable result edge and its original field base. `main` exercises the paths in the recorded build but is outside the checked-body slice. Writable assignments through a call, explicit `->` outside a twin's return path, optional and error results, and iterator twins are not checked here.
