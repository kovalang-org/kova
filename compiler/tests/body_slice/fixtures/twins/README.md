# twins

Two `#also_mut` pairs on a plain record return a whole scalar place. Each written body is checked twice. `through` calls `number` in a condition and on a return path; only the call on the writable body's return path selects the writable `number` slot. Each pair shares a source span and has two distinct checked-image body keys, one with role `writable`.

`main` exercises both paths in the recorded build but is outside the body slice. Calls and field places do not yet have sealed facts here, so the fixture compares the four checked bodies, not their lowered graphs. Writable assignments through a call, explicit `->` outside a twin's return path, optional and error results, and iterator twins are not checked here.
