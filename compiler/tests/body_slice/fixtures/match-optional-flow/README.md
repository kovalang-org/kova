# Optional payloads

An immutable optional integer is read in place after a value-only match arm proves its tag. When the null arm leaves and both value arms reach the end, the proof survives the join. An arm grouping null with a value establishes no proof. An endless loop carries the proof out when it holds at every `break`. The checked image compares the four bodies, including payload projections and unwrap boundaries, and derives their reach and ordinals without recorded body rows.

Writable optionals are outside this slice. Writes that may store null and writable borrows of the whole optional need to end its proof, and loops need to recheck their heads when a back edge can end it.
