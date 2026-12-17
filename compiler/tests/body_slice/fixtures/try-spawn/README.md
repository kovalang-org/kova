Fallible tasks transport the full call result. The result write takes only the success payload; each group records one error to pass up even when several tasks can fail.
