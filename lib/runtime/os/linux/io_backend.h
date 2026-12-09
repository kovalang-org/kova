// The I/O backend of this build: the epoll backend (`os/linux/io_epoll.h`) where it can run,
// else one thread per task.
// The compiler requests automatic selection for eligible Kova executables. Let
// the actual C command qualify its target and features, including flags added by
// wrappers and the host `cc`. Direct fixture requests still fail on a bad mode.
#if defined(KOVA_INTERNAL_IO_AUTO) || defined(KOVA_INTERNAL_IO_EPOLL)
#if !defined(__linux__) || !(defined(__x86_64__) || defined(__aarch64__)) || !defined(__LP64__)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL requires x86-64 or arm64 Linux (LP64)"
#elif !defined(__clang__) && (!defined(__GNUC__) || __GNUC__ < 15)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL requires Clang or GCC 15 or later"
#elif defined(KOVA_LIBRARY)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support library builds"
#elif (defined(__CET__) && (__CET__ & 2)) || defined(__ARM_FEATURE_GCS_DEFAULT)
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support shadow stacks"
#elif defined(__has_feature)
#if __has_feature(memory_sanitizer) || __has_feature(hwaddress_sanitizer) || \
    __has_feature(safe_stack) || __has_feature(shadow_call_stack) || \
    (__has_feature(leak_sanitizer) && !__has_feature(address_sanitizer))
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support this stack instrumentation"
#elif !defined(__clang__) && (__has_feature(undefined_behavior_sanitizer) || \
    __has_feature(address_sanitizer) || __has_feature(thread_sanitizer))
#define KOVA_IO_UNSUPPORTED "KOVA_INTERNAL_IO_EPOLL does not support GCC sanitizer builds"
#endif
#endif
#if defined(KOVA_IO_UNSUPPORTED)
#ifdef KOVA_INTERNAL_IO_EPOLL
#define KOVA_IO_ERROR_(x) _Pragma(#x)
#define KOVA_IO_ERROR(x) KOVA_IO_ERROR_(x)
KOVA_IO_ERROR(GCC error KOVA_IO_UNSUPPORTED)
#undef KOVA_IO_ERROR
#undef KOVA_IO_ERROR_
#undef KOVA_INTERNAL_IO_EPOLL
#endif
#undef KOVA_IO_UNSUPPORTED
#elif !defined(KOVA_INTERNAL_IO_EPOLL)
#define KOVA_INTERNAL_IO_EPOLL 1
#endif
#endif
