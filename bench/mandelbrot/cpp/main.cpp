// mandelbrot, from the Computer Language Benchmarks Game: the Mandelbrot set on a 3,001×3,001
// grid, up to 50 iterations per pixel, written to stdout as a binary PBM image one packed row at
// a time.
#include <array>
#include <cstddef>
#include <cstdint>
#include <iostream>

namespace {

constexpr std::size_t size = 3001;
constexpr int max_iterations = 50;

bool in_set(double real, double imag) {
    double zr = 0.0;
    double zi = 0.0;
    double zr_squared = 0.0;
    double zi_squared = 0.0;
    for (int i = 0; i < max_iterations; ++i) {
        zi = 2.0 * zr * zi + imag;
        zr = zr_squared - zi_squared + real;
        zr_squared = zr * zr;
        zi_squared = zi * zi;
        if (zr_squared + zi_squared > 4.0) {
            return false;
        }
    }
    return true;
}

}  // namespace

int main() {
    std::ios::sync_with_stdio(false);
    std::cout << "P4\n" << size << ' ' << size << '\n';
    for (std::size_t y = 0; y < size; ++y) {
        std::array<std::uint8_t, (size + 7) / 8> row{};
        double imag = 2.0 * static_cast<double>(y) / size - 1.0;
        for (std::size_t x = 0; x < size; ++x) {
            double real = 2.0 * static_cast<double>(x) / size - 1.5;
            if (in_set(real, imag)) {
                row[x / 8] |= 0x80 >> (x % 8);
            }
        }
        std::cout.write(reinterpret_cast<const char*>(row.data()), row.size());
    }
}
