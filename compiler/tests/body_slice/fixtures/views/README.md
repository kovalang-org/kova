# views

`let`s that name an owned local or a read-only parameter of that record, a view of the place that moves nothing, and `let`s of such views, which lie where they do; functions whose result is marked `in` a parameter, returning that parameter, a view of it or a view of a view, on one path or two; a change to a viewed place after the view's last read, and one on a path the view's read is not on. Their facts hold the views and parameters as read-only views that nothing drops, the parameter `in` names as the caller's place, read by address, and the returned view borrowed.

A view read after a change to the place it lies in is borrows-reject's. Untyped bindings and their type insertions are checked in view-locals. The in-results fixtures check non-record results; writable-views checks writable scalar names. A parameter named `_` leaves its function outside the slice.
