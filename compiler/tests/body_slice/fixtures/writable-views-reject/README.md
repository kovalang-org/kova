# writable-views-reject

Reading or assigning a backing place ends the writable name on that path. A later use reports the original conflict, even on the next loop pass. A writable name cannot borrow a read-only local or parameter, be declared with `var`, or be assigned as if it owned the storage.
