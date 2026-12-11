#include <stdint.h>

int kova_native_read_string(void);
void kova_copy_run_fail(void);

#ifdef __APPLE__
#define START "_kova_start"
#define CHECK_START "_kova_heap_check_start"
#else
#define START "kova_start"
#define CHECK_START "kova_heap_check_start"
#endif

// A function the program links by a runtime name, through an asm label.
int answer(void) __asm__(START);
// A variable too.
extern int counted __asm__(CHECK_START);
