# twins-reject

A read-only method may return a scalar from another read-only method. The writable twin cannot hand that scalar out as a place: `read_only` has no writable twin. The `place-return` diagnostic belongs to the writable check of the shared body and comes after the other bodies’ diagnostics. Both checks compare it with the recording.
