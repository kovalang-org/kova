// The I/O backend of this build: the epoll backend (`os/linux/io_epoll.h`) where it can run,
// else one thread per task.
// The compiler requests automatic selection for eligible Kova executables. Let
// the actual C command qualify its target and features, including flags added by
// wrappers and the host `cc`. Direct fixture requests still fail on a bad mode.
// Automatic selection refused by the C compiler or its flags leaves a symbol in the object,
// `KOVA_IO_REFUSED`, which `kova` reads to say why the program runs on threads.
#if defined(KOVA_INTERNAL_IO_AUTO) || defined(KOVA_INTERNAL_IO_EPOLL)
#if !defined(__linux__) || !(defined(__x86_64__) || defined(__aarch64__)) || !defined(__LP64__)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL requires x86-64 or arm64 Linux (LP64)"
#elif !defined(__clang__) && (!defined(__GNUC__) || __GNUC__ < 13)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL requires Clang or GCC 13 or later"
#define KOVA_IO_REFUSED kova_io_refused_compiler
#elif defined(KOVA_LIBRARY)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support library builds"
#elif __has_feature(memory_sanitizer) || __has_feature(hwaddress_sanitizer) || \
    __has_feature(safe_stack) || __has_feature(shadow_call_stack) || \
    (__has_feature(leak_sanitizer) && !__has_feature(address_sanitizer))
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support this stack instrumentation"
#define KOVA_IO_REFUSED kova_io_refused_flags
// GCC's sanitizers by its own macros, which GCC 13 has and `__has_feature` (GCC 14 on) repeats.
// GCC's UndefinedBehaviorSanitizer and LeakSanitizer alone define none before GCC 14: the first
// keeps no state per stack, so the fiber switch is no matter to it, and the second adds only its
// runtime, which `kova_fiber_abi_supported` finds at start-up. GCC's ShadowCallStack (arm64)
// defines none either and has no runtime to find: it needs x18 set up by its user, which no C
// library does. A shadow-stack flag (`-fcf-protection`, arm64's GCS) isn't refused: it marks
// this object, but a program is marked only when all its objects are, and Kova's own isn't;
// `kova_fiber_abi_supported` finds a shadow stack a C library turns on anyway before the
// first fiber starts.
#elif !defined(__clang__) && (defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__) || \
    defined(__SANITIZE_HWADDRESS__) || __has_feature(undefined_behavior_sanitizer) || \
    __has_feature(address_sanitizer) || __has_feature(thread_sanitizer))
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support GCC sanitizer builds"
#define KOVA_IO_REFUSED kova_io_refused_flags
#endif
#if defined(KOVA_IO_UNSUPPORTED)
#ifdef KOVA_INTERNAL_IO_EPOLL
#define KOVA_IO_ERROR_(x) _Pragma(#x)
#define KOVA_IO_ERROR(x) KOVA_IO_ERROR_(x)
KOVA_IO_ERROR(GCC error KOVA_IO_UNSUPPORTED)
#undef KOVA_IO_ERROR
#undef KOVA_IO_ERROR_
#undef KOVA_INTERNAL_IO_EPOLL
#elif defined(KOVA_IO_REFUSED)
__attribute__((used, visibility("hidden"))) const char KOVA_IO_REFUSED = 0;
#endif
#undef KOVA_IO_UNSUPPORTED
#undef KOVA_IO_REFUSED
#elif !defined(KOVA_INTERNAL_IO_EPOLL)
#define KOVA_INTERNAL_IO_EPOLL 1
#endif
#endif

// The epoll backend's tasks suspend: it is the transport `os/sys.h` describes.
#ifdef KOVA_INTERNAL_IO_EPOLL
#define KOVA_TASKS_SUSPEND 1
#endif
