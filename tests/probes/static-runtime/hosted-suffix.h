// A C host's compiler preprocesses this (`cc -E -P -I lib`) to name the hosted runtime
// (`kova-runtime/libkova-runtime-<mode><suffix>.so`) whose layouts match what that same
// compiler makes of `layout.h`. The installed libraries are built with Clang; the runtime's
// own rule (`runtime/os/linux/io_backend.h`) decides whether this compiler gets the epoll
// backend, and every layout that differs by backend depends on `KOVA_INTERNAL_IO_EPOLL`.
#define KOVA_INTERNAL_IO_AUTO 1
#include "runtime/os/linux/io_backend.h"
#ifndef KOVA_INTERNAL_IO_EPOLL
-threads
#endif
