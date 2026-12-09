/* <stddef.h> for Aro. kova: honours glibc's __need_* protocol, as GCC's and Clang's do. */
#if !defined(__need_size_t) && !defined(__need_ptrdiff_t) && !defined(__need_wchar_t) && \
    !defined(__need_NULL) && !defined(__need_wint_t) && !defined(__need_max_align_t) && \
    !defined(__need_offsetof)
#define __need_size_t
#define __need_ptrdiff_t
#define __need_wchar_t
#define __need_NULL
#define __need_max_align_t
#define __need_offsetof
#if __STDC_VERSION__ >= 202311L
#define __STDC_VERSION_STDDEF_H__ 202311L
#define __need_nullptr_t
#define __need_unreachable
#endif
#endif

#if defined(__need_ptrdiff_t) && !defined(_ARO_PTRDIFF_T)
#define _ARO_PTRDIFF_T
typedef __PTRDIFF_TYPE__ ptrdiff_t;
#endif
#undef __need_ptrdiff_t

#if defined(__need_size_t) && !defined(_ARO_SIZE_T)
#define _ARO_SIZE_T
typedef __SIZE_TYPE__ size_t;
#endif
#undef __need_size_t

#if defined(__need_wchar_t) && !defined(_ARO_WCHAR_T)
#define _ARO_WCHAR_T
typedef __WCHAR_TYPE__ wchar_t;
#endif
#undef __need_wchar_t

#if defined(__need_wint_t) && !defined(_ARO_WINT_T)
#define _ARO_WINT_T
typedef __WINT_TYPE__ wint_t;
#endif
#undef __need_wint_t

#if defined(__need_max_align_t) && !defined(_ARO_MAX_ALIGN_T)
#define _ARO_MAX_ALIGN_T
#ifdef __APPLE__
/* kova: Apple's, as Clang's __stddef_max_align_t.h has it */
typedef long double max_align_t;
#else
/* the field names GCC uses */
typedef struct {
  long long __max_align_ll __attribute__((__aligned__(__alignof__(long long))));
  long double __max_align_ld __attribute__((__aligned__(__alignof__(long double))));
} max_align_t;
#endif
#endif
#undef __need_max_align_t

#ifdef __need_NULL
#undef NULL
#define NULL ((void*)0)
#endif
#undef __need_NULL

#ifdef __need_offsetof
#define offsetof(T, member) __builtin_offsetof(T, member)
#endif
#undef __need_offsetof

#if defined(__need_nullptr_t) && !defined(_ARO_NULLPTR_T)
#define _ARO_NULLPTR_T
typedef typeof(nullptr) nullptr_t;
#endif
#undef __need_nullptr_t

#ifdef __need_unreachable
#define unreachable() __builtin_unreachable()
#endif
#undef __need_unreachable
