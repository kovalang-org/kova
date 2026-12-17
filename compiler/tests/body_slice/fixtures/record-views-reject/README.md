# Writable view refusals

A direct read or write of held storage conflicts with a later use of its writable name. A call cannot borrow one field through both its original and its writable name. The overlap precedes the first operand’s type error. Returning the value behind a writable owner view requires leaving a replacement. An explicit `own` on a plain record view is refused: reading the record copies it. Diagnostics, including their fixes and edits, compare without exclusions.
