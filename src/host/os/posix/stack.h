// A thread of its own for a deep check.

int32_t kovac_host_fresh_stack(kovac_host_resume resume, void *state, const void *options, void *result) {
    long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) return EINVAL;
    struct stack_call call = {resume, state, options, result, (size_t)page, 0};
    pthread_attr_t attr;
    int err = pthread_attr_init(&attr);
    if (err) return err;
    pthread_t thread;
    err = pthread_attr_setstacksize(&attr, FRESH_STACK_SIZE);
    if (!err) err = pthread_attr_setguardsize(&attr, call.guard);
    // pthread_join is a cancellation point. Keep the borrowed frames alive even
    // if the caller is cancelled, and never accept a partially written result.
    int prior;
    if (!err) err = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &prior);
    if (err) {
        pthread_attr_destroy(&attr);
        return err;
    }
    err = pthread_create(&thread, &attr, run_on_stack, &call);
    pthread_attr_destroy(&attr);
    if (!err) {
        void *done;
        if (pthread_join(thread, &done) != 0 || done != &call) abort();
        err = call.error;
    }
    if (pthread_setcancelstate(prior, NULL) != 0) abort();
    return err;
}
