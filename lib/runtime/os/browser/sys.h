// A browser's side of `os/sys.h`: one thread, JavaScript for clocks, entropy and the console
// (`os/browser/system.h`), and no way to block.

// JavaScript's errors come as exceptions, never as a number.
KOVA_SYS uint8_t kova_os_failure(kova_sys_error e) {
    (void)e;
    return 4;
}

KOVA_SYS struct kova_sys_c_error kova_sys_c_error(void) {
    return (struct kova_sys_c_error){0, 0};
}

KOVA_SYS void kova_sys_c_error_restore(struct kova_sys_c_error e) {
    (void)e;
}

// ── Waits ───────────────────────────────────────────────────────────────────────────────────
// The thread is the page's own, and may not sleep. A wait suspends its task (`os/browser/tasks.h`), so none comes here.
KOVA_COLD kova_browser_waits(void) {
    kova_panic("a wait that a page's thread can't do", kova_caller);
}

KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until) {
    if (__atomic_load_n(word, __ATOMIC_RELAXED) == expected && kova_sys_monotonic() < until) kova_browser_waits();
}

KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected) {
    kova_sys_address_wait_until(word, expected, UINT64_MAX);
}

KOVA_SYS void kova_sys_address_release(uint32_t *word, int n) {
    (void)word;
    (void)n;
}

KOVA_SYS kova_sys_error kova_sys_wakeup_open(struct kova_sys_wakeup *w) {
    (void)w;
    return 0;
}

KOVA_SYS void kova_sys_wakeup_close(struct kova_sys_wakeup *w) {
    (void)w;
}

KOVA_SYS void kova_sys_wait(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n, uint64_t until) {
    (void)w;
    (void)on;
    (void)n;
    if (kova_sys_monotonic() < until) kova_browser_waits();
}

// ── Clocks ──────────────────────────────────────────────────────────────────────────────────
KOVA_SYS uint64_t kova_sys_monotonic(void) {
    return (uint64_t)(kova_js_monotonic() * 1e6);
}

KOVA_SYS uint32_t kova_sys_wall(int64_t *seconds) {
    const int64_t ms = (int64_t)kova_js_wall(), left = ms % 1000;
    *seconds = ms / 1000 - (left < 0);
    return (uint32_t)(left < 0 ? left + 1000 : left) * 1000000;
}

// ── The one thread ──────────────────────────────────────────────────────────────────────────
KOVA_SYS kova_sys_error kova_sys_thread_launch(struct kova_sys_thread *id, size_t stack, void *(*run)(void *), void *arg) {
    (void)id;
    (void)stack;
    (void)run;
    (void)arg;
    return 1;
}

KOVA_SYS kova_sys_error kova_sys_thread_join(const struct kova_sys_thread *id) {
    (void)id;
    return 1;
}

KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id) {
    (void)id;
    return false;
}

KOVA_SYS size_t kova_sys_cpus(void) {
    return 1;
}

KOVA_SYS void kova_sys_at_fork(void (*before)(void), void (*after)(void)) {
    (void)before;
    (void)after;
}

KOVA_SYS void kova_sys_thread_name(const char *name) {
    (void)name;
}

KOVA_SYS void kova_sys_yield(void) {
}

// ── Memory ──────────────────────────────────────────────────────────────────────────────────
#ifdef __EMSCRIPTEN__
size_t malloc_usable_size(void *p);
KOVA_SYS size_t kova_sys_usable_size(void *p) {
    return malloc_usable_size(p);
}
#endif

KOVA_SYS void *kova_sys_alloc_aligned(size_t n, size_t alignment) {
    void *p;
    return posix_memalign(&p, alignment, n) == 0 ? p : NULL;
}

KOVA_SYS size_t kova_sys_page(void) {
    return 65536;
}

// The engine takes no page back.
KOVA_SYS void kova_sys_drop_pages(void *p, size_t n) {
    (void)p;
    (void)n;
}

// Memory the instance used before is cleared at once; what the engine gives for it is zero already.
KOVA_SYS void *kova_sys_map(size_t n, size_t alignment) {
    if (alignment <= 16) return (calloc)(n, 1);
    void *p = kova_sys_alloc_aligned(n, alignment);
    return p == NULL ? NULL : memset(p, 0, n);
}

KOVA_SYS bool kova_sys_deny(void *p, size_t n) {
    (void)p;
    (void)n;
    return false;
}

KOVA_SYS void kova_sys_unmap(void *p, size_t n) {
    (void)n;
    (free)(p);
}

// ── Entropy ─────────────────────────────────────────────────────────────────────────────────
KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n) {
    // The most one call gives.
    for (; n > 65536; p += 65536, n -= 65536) kova_js_random(p, 65536);
    if (n != 0) kova_js_random(p, n);
    return 0;
}

KOVA_SYS const char *kova_sys_entropy_call(void) {
    return "crypto.getRandomValues";
}

KOVA_SYS const char *kova_sys_decimal_point(void) {
    return ".";
}

// ── The end of the program, and its last words ──────────────────────────────────────────────
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    (void)until;
    const int32_t stream = kova_panicking != 0 ? KOVA_JS_PANIC : KOVA_JS_ERROR;
    for (size_t i = 0; i < n; i++)
        if (parts[i].n != 0) kova_js_write(stream, parts[i].p, parts[i].n);
    return true;
}

// Without C JavaScript has the message, which it was given to write.
KOVA_SYS void kova_sys_note(const char *path, struct kova_sys_part text) {
#ifdef __EMSCRIPTEN__
    if (kova_note != NULL) kova_note(path, text.p, text.n);
#endif
    (void)path;
    (void)text;
}

#ifdef __EMSCRIPTEN__
static bool kova_page_calls(void); // `tasks.h`: whether the page made the running call.
#endif
KOVA_SYS void kova_sys_abort(void) {
#ifdef __EMSCRIPTEN__
    extern void kova_js_end(bool by_page);
    kova_js_end(kova_page_calls());
#endif
    __builtin_trap();
}

// ── Start-up, and the stack ─────────────────────────────────────────────────────────────────
// The linker's bounds of the stack in linear memory. It lies first there, so that an overflow is an address
// below 0, at the end of 4 GiB, which the engine traps: the heap never has the last page. Only a frame of more
// than 64 KiB, in a program that has nearly all of the 4 GiB, could reach past that page into data.
extern uint8_t __stack_low[], __stack_high[];

// Below what address a function of Kova's may take no frame: `KOVA_PAGE_SPARE` above the end of a task's own stack,
// and 0 on this one. In a program with tasks each compares its frame with it, and calls this.
KOVA_EXPORT uintptr_t kova_stack_end;
KOVA_RT_COLD kova_page_overflow(void) {
    kova_panic_overflow();
}

KOVA_SYS struct kova_stack kova_sys_stack(void) {
    if (kova_stack_end != 0) return (struct kova_stack){kova_stack_end - KOVA_PAGE_SPARE, KOVA_PAGE_STACK};
    return (struct kova_stack){(uintptr_t)__stack_low, (size_t)(__stack_high - __stack_low)};
}

KOVA_SYS size_t kova_sys_start(bool testing) {
    (void)testing;
    return kova_sys_stack().size;
}

// ── Faults ──────────────────────────────────────────────────────────────────────────────────
KOVA_SYS void kova_sys_faults_start(void (*handler)(const struct kova_sys_fault *)) {
    (void)handler;
}

KOVA_SYS bool kova_sys_faults_thread(void) {
    return true;
}

KOVA_SYS void kova_sys_walk_start(struct kova_sys_walk *w, const struct kova_sys_fault *fault) {
    (void)fault;
    w->none = 0;
}

KOVA_SYS uintptr_t kova_sys_walk_next(struct kova_sys_walk *w, uintptr_t *frame) {
    (void)w, (void)frame;
    return 0;
}

KOVA_SYS bool kova_sys_readable(uintptr_t p) {
    return p / 65536 < __builtin_wasm_memory_size(0);
}
