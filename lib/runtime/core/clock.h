// The clocks' C: the bodies of `std::os`'s `clock`, `wall`, `sim_set_now` and `sleep`. A sleep on a
// simulated world with turns is `kova_sim_sleep`'s (`turns.h`).

// `os::clock(world)`: the real OS's monotonic clock for `NULL`, else the simulated world's
// fake one, a switch point as every call through it; nanoseconds.
KOVA_RT_INLINE uint64_t kova_os_clock(void *world, const char *at) {
    if (world == NULL) return kova_mono();
    return kova_sim_here(world, at)->clock;
}

// `os::wall(world, &seconds)`: the calendar time, the real OS's `CLOCK_REALTIME` for `NULL`,
// else the simulated world's calendar clock, a switch point: what it was set to, `wall`,
// plus the span its fake clock has moved since, `clock - wall_at`. Whole seconds from
// 1970-01-01T00:00:00Z into `*seconds`, rounded down; the nanoseconds past them, the result.
// A simulated calendar moved past 9999-12-31T23:59:59.999999999Z panics: a test set it there.
KOVA_RT_INLINE uint32_t kova_os_wall(void *world, int64_t *seconds, const char *at) {
    if (world == NULL) {
        struct timespec now;
        clock_gettime(CLOCK_REALTIME, &now);
        *seconds = (int64_t)now.tv_sec;
        return (uint32_t)now.tv_nsec;
    }
    const uint32_t nanos = kova_sim_wall(kova_sim_here(world, at), seconds);
    if (*seconds > INT64_C(253402300799)) kova_panic("the simulated calendar clock would pass 9999-12-31T23:59:59.999999999Z, the last `std::Timestamp`: set it earlier with `sim.set_now`", at);
    return nanos;
}

// `os::sim_set_now(world, seconds, nanos)`: sets the simulated world's calendar clock, from
// which its fake clock, which stays, moves it on; a switch point.
KOVA_RT_INLINE void kova_os_sim_set_now(void *world, int64_t seconds, uint32_t nanos, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    w->wall_seconds = seconds;
    w->wall_nanos = nanos;
    w->wall_at = w->clock;
}

// `os::sleep(world, stop, ns)`: waits for `ns` nanoseconds to pass on the real OS's clock,
// for `NULL`, else on the simulated world's fake one, and gives 0, or the reason the stop of
// the capability it sleeps through has stopped, at once or while it sleeps (`stop.h`): a
// deadline on it that comes first ends the sleep there. A task alone on its world, where no
// group has tasks, waits with none to run meanwhile, so the clock moves at once; a sleep of
// 0 is a switch point. A signal's interruption sleeps the rest.
KOVA_RT_INLINE uint8_t kova_os_sleep(void *world, void *stop, uint64_t ns, const char *at) {
    if (kova_stop_reason(stop) != 0) return (uint8_t)kova_stop_reason(stop);
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (world == NULL && kova_io_group != NULL) {
        if (ns != 0) {
            const uint64_t now = kova_mono();
            const uint64_t until = ns > UINT64_MAX - now ? UINT64_MAX : now + ns;
            kova_io_park_until(-1, 0, NULL, stop, until, at);
        }
        return (uint8_t)kova_stop_reason(stop);
    }
#endif
    if (world == NULL && stop != NULL) return kova_stop_sleep(stop, ns, at);
    if (world == NULL) {
        kova_no_native_wait(at);
        struct timespec left = {(time_t)(ns / 1000000000u), (long)(ns % 1000000000u)};
        while (nanosleep(&left, &left) != 0 && errno == EINTR) {
        }
        return 0;
    }
    struct kova_world *w = kova_sim_mine(world, at);
    // Its deadline is later than the clock, as it hasn't stopped.
    const uint64_t deadline = kova_stop_until(stop);
    if (deadline - w->clock < ns) ns = deadline - w->clock;
    if (ns > (uint64_t)INT64_MAX - w->clock) kova_panic("the simulated clock would pass the largest `std::Duration` from its start: sleep for less", at);
    if (ns > 0 && w->turns != NULL) {
        kova_sim_sleep(w, w->clock + ns, stop, at);
    } else {
        w->clock += ns;
        kova_sim_here(w, at);
    }
    return (uint8_t)kova_stop_reason(stop);
}
