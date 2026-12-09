// C17 or later, as GCC 15 (C23) and Clang 21 (C17) give by default.
#if __STDC_VERSION__ < 201710L
#error compiled as C11
#endif

int c_standard(void) { return __STDC_VERSION__ >= 201710L; }
