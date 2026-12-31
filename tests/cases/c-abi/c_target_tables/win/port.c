#include <windows.h>
int port(void) { return GetFileVersionInfoSizeW(L"", NULL) == 0 ? 2 : 0; }
