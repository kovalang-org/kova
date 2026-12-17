#include <stdio.h>
#include <stdlib.h>
#if !defined(__has_feature)
#define __has_feature(x) 0
#endif
__attribute__((constructor)) static void note(void) {
    if (getenv("SHOW_C_SANITIZER")) {
#if __has_feature(address_sanitizer)
        puts("C was compiled with AddressSanitizer");
#elif __has_feature(thread_sanitizer)
        puts("C was compiled with ThreadSanitizer");
#endif
    }
}
