// The locale (`os/sys.h`) on POSIX systems. Not `localeconv`, whose one buffer two threads would share.
#include <langinfo.h>

KOVA_SYS const char *kova_sys_decimal_point(void) {
    return nl_langinfo(RADIXCHAR);
}
