# writable-view-conflicts

On a loop's back edge, the second writable name conflicts with the first; the write through the second name does not repeat that diagnostic. Taking the backing cell's address with `ptr::of(mut x)` ends its writable view as a mutable borrow, not as a read.
