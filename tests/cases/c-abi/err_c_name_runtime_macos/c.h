#include <stdint.h>

int kova_native_read_string(void);
void kova_copy_run_fail(void);

// A function the program links by a runtime name, through an asm label.
int answer(void) __asm__("_kova_start");
// A variable too.
extern int counted __asm__("_kova_heap_check_start");
