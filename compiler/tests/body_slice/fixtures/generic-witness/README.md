# Generic interface borrows

`total<T: Shape>` borrows two `T` parameters as `Shape`. The checker builds one symbolic body. `main` infers two instances, in call order; specialization visits the last first. Each instance selects its own witness and both borrows in that instance reuse it. The two method declarations are reached through the witnesses, not through calls in `main`.

The receipt joins the materialized instances by source span and canonical type arguments. It compares full concrete rows and fact overlays, including the selected table at each borrow. The ordinary methods and dispatch slots are compared too. The symbolic template has no executable key; the graph receipt does not lower the concrete copies.
