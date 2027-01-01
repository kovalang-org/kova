struct kova_log_second { int64_t second; uint8_t text[20]; };
KOVA_LOCAL(struct kova_log_second, kova_stamp)

// Keep each thread's last whole second. Simulated and real clocks can displace each
// other but never share a result unless their timestamps agree to the second.
KOVA_RT bool kova_os_log_stamp(const struct kova_native_mut_bytes *buf, int64_t second, bool save, const char *at) {
    (void)at;
    struct kova_log_second *last = kova_stamp_here();
    if (buf->count < sizeof last->text) return false;
    if (save) {
        last->second = second;
        memcpy(last->text, buf->items, sizeof last->text);
    } else {
        if (last->second != second || !last->text[0]) return false;
        memcpy(buf->items, last->text, sizeof last->text);
    }
    return true;
}

// Reuse the float formatter without allocating a temporary string. At most a sign,
// 17 digits, a point and e-324 (or 0.000 before the digits for fixed notation), plus NUL.
KOVA_RT size_t kova_os_log_float(const struct kova_native_mut_bytes *buf, double value, bool single, const char *at) {
    (void)at;
    if (buf->count < 32) return 0;
    kova_string out = {.ptr = buf->items, .cap = buf->count};
    kova_fmt_float(&out, value, single, false);
    return out.len;
}

// A claim, not a lock that blocks a worker: a writer may park while it owns the stream.
// The one deadline covers the claim and every piece of the write. In particular, callers
// queued behind a stalled reader don't each start a new second when they get to the front.
KOVA_STATE struct {
    bool busy, cut;
    uint64_t lost;
} kova_log;

static void kova_log_drop(void) {
    __atomic_fetch_add(&kova_log.lost, 1, __ATOMIC_RELAXED);
}

KOVA_RT void kova_os_log_write(void *world, void *parent, const struct kova_native_mut_bytes *buf, bool json, const char *at) {
    if (buf->count <= 32) return;
    uint8_t *line = buf->items + 32;
    if (world != NULL) {
        // A simulated stream takes the whole line in one turn. No real stream state is shared.
        (void)kova_os_sim_write(world, 2, line, buf->count - 32, at);
        return;
    }
    struct kova_stop stop = {.parent = parent, .until = kova_sys_monotonic() + 1000000000, .due = KOVA_TIMED_OUT};
    while (__atomic_exchange_n(&kova_log.busy, true, __ATOMIC_ACQUIRE)) {
        if (kova_os_sleep(NULL, &stop, 100000, at) != 0) {
            kova_log_drop();
            return;
        }
    }
    const uint64_t lost = __atomic_load_n(&kova_log.lost, __ATOMIC_RELAXED);
    if (lost != 0) {
        // Replace the opening brace. At most 8 + 20 + 1 bytes, plus the possible newline.
        if (json) ++line;
        *--line = json ? ',' : ' ';
        for (uint64_t n = lost; n != 0; n /= 10) *--line = (uint8_t)('0' + n % 10);
        line -= json ? 8 : 5;
        memcpy(line, json ? "{\"lost\":" : "lost=", json ? 8 : 5);
        stop.until = 0; // Probe only until a line gets through.
    }
    if (kova_log.cut) *--line = '\n';
    size_t left = buf->count - (size_t)(line - buf->items);
    while (left != 0) {
        const int64_t n = kova_sys_log(line, left, &stop, at);
        if (n > 0) {
            line += n;
            left -= (size_t)n;
            kova_log.cut = left != 0 && line[-1] != '\n';
        } else if (n < 0 || kova_os_sleep(NULL, &stop, 1000000, at) != 0) {
            kova_log_drop();
            break;
        }
    }
    // Drops while we held the claim belong on the next line.
    if (left == 0 && lost != 0) __atomic_fetch_sub(&kova_log.lost, lost, __ATOMIC_RELAXED);
    __atomic_store_n(&kova_log.busy, false, __ATOMIC_RELEASE);
}
