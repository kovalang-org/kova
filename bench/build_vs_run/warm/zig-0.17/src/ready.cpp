// Zig builds its C++ library too, once per machine; libghostty-vt has C++ in it.
#include <iostream>

extern "C" void ready() { std::cout << "ready\n"; }
