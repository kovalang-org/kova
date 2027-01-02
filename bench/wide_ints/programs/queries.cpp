#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

using U = unsigned __int128;
using I = __int128;

uint64_t timestamp(uint64_t seed, uint64_t offset) {
    uint64_t t;
    if (__builtin_add_overflow(seed, offset, &t)) std::abort();
    return t;
}

U asof(uint64_t seed, size_t n, bool ordered) {
    std::vector<uint64_t> times;
    for (size_t i = 0; i < 4096; ++i) times.push_back(timestamp(seed, i * 13));
    U total = 0;
    uint64_t x = seed;
    for (size_t i = 0; i < n; ++i) {
        x = x * 6364136223846793005ULL + 1;
        auto t = timestamp(seed, ordered ? i % 53248 : (x >> 32) % 53248);
        size_t first = 0, last = times.size();
        while (first != last) {
            size_t pivot = (first + last) >> 1;
            if (t < times.at(pivot)) last = pivot;
            else first = pivot + 1;
        }
        if (__builtin_add_overflow(total, U(t) * times.at(first - 1), &total)) std::abort();
    }
    return total;
}

I mark(uint64_t x, size_t n) {
    I total = 0;
    for (size_t i = 0; i < n; ++i) {
        uint32_t prev = x;
        x = x * 6364136223846793005ULL + 1;
        uint32_t price = x;
        int32_t lots = x >> 32;
        if (__builtin_add_overflow(total, (I(price) - prev) * lots, &total)) std::abort();
    }
    return total;
}

void digits(U x) {
    if (x >= 10) digits(x / 10);
    std::cout << int(x % 10);
}

int main(int argc, char** argv) {
    if (argc != 4) return 2;
    std::string_view name = argv[1];
    auto seed = std::stoull(argv[2]), n = std::stoull(argv[3]);
    if (name == "mark") {
        I value = mark(seed, n);
        if (value < 0) std::cout << '-';
        digits(value < 0 ? -U(value) : U(value));
    } else if (name == "asof" || name == "ordered") {
        digits(asof(seed, n, name == "ordered"));
    } else return 2;
    std::cout << '\n';
}
