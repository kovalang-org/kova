A test can propagate `IoError` and take `io` from the runner. A function in the same file instead needs a helper and panics if that helper fails.
