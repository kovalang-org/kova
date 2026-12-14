// glibc's additional caller-frees functions. Include their declarations before poisoning them.
#include <dirent.h>
#include <execinfo.h>
#include <malloc.h>
#include <stdlib.h>
#include <wchar.h>

#pragma GCC poison get_current_dir_name canonicalize_file_name open_wmemstream backtrace_symbols
#pragma GCC poison scandirat memalign pvalloc malloc_usable_size
