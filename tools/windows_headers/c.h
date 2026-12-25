// Windows' own, as a program would include them: <winsock2.h> comes before <windows.h>.
#include <winsock2.h>
#include <windows.h>
#include <stdio.h>

#define MEMORY_SIZE sizeof(MEMORYSTATUSEX)
#define PAGE_SIZE sizeof(MEMORY_BASIC_INFORMATION)
