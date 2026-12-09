// What the OS itself decides of a link's own mode, which `fs::lstat` gives, so the test checks
// each OS's answer where it runs; and who runs it, as the superuser is refused nothing.
#include <unistd.h>
#ifdef __APPLE__
// A link is made `0o777` under the umask.
#define LINK_MODE_UMASKED 1
#else
// A link is `0o777`, whatever the umask.
#define LINK_MODE_UMASKED 0
#endif
