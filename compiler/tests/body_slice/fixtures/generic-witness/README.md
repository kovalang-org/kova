# Generic interface borrows

`total<T: Shape>` borrows two `T` parameters as `Shape`. The checker builds one symbolic body. `main` infers two instances, in call order; specialization visits the last first. Each instance selects its own witness and both borrows in that instance reuse it. The two method declarations are reached through the witnesses, not through calls in `main`.

The receipt compares the interface, substituted operand type and table number at each borrow in the concrete checked image, joined by the template's source span and the inferred argument's canonical type key. It also compares ordinary method and dispatch rows, and the ordered source sites and concrete target keys of generic calls, including both calls to `total<Circle>`. The template, caller and instance rows are not compared in full: concrete instance bodies and fact overlays are not materialized here. Graphs whose facts are not sealed are not lowered here.
