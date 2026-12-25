// What the linker refuses by name, one at a time.
#if defined CONSTRUCTOR
extern int elsewhere();
int n;
__attribute__((constructor)) static void start() { n = elsewhere(); }
#elif defined THREAD_LOCAL
_Thread_local int per_thread = 3;
int read() { return per_thread; }
#elif defined COMDAT
inline __attribute__((noinline)) int shared(int n) { return n + 1; }
int use(int n) { return shared(n); }
#elif defined EXCEPTION
void elsewhere();
int caught() {
    try { elsewhere(); } catch (...) { return 1; }
    return 0;
}
#elif defined POSITION_INDEPENDENT
extern int elsewhere;
int read() { return elsewhere; }
#else
int plain(int n) { return n; }
#endif
