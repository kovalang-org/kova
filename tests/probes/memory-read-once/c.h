#include <stdint.h>
struct row { uint32_t key; uint32_t a[24]; };
struct table { uint32_t count; struct row rows[2]; };
struct shelf { uint32_t pad; struct table t; };
struct shelf *watch_page(void);
struct shelf *watch_page_again(void);
/* Between these, the items change after each access. */
void watch_start(void);
void watch_stop(void);
