# Projected ownership refusals

A take on one incoming path makes the field unavailable after the join. A view used after its field moves keeps that field borrowed. An item view cannot be returned under the name of another slice. Assignment to an owning local requires `own` on a field being taken. An owning-field assignment that reads a moved source and ends a live destination view reports both errors without a redundant `own` edit. The checker also refuses to check either a take or a store of an owning field in a loop until it can track field availability across passes.
