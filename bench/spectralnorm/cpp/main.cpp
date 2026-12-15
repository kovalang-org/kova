// spectral-norm, from the Computer Language Benchmarks Game: the spectral norm of an infinite
// matrix, truncated to 3,200×3,200, by ten rounds of the power method. Prints the norm and the
// first component of the final vector.
#include <cmath>
#include <cstddef>
#include <iomanip>
#include <iostream>
#include <vector>

namespace {

constexpr std::size_t size = 3200;

double matrix_entry(std::size_t row, std::size_t col) {
    std::size_t diagonal = row + col;
    return 1.0 / static_cast<double>(diagonal * (diagonal + 1) / 2 + row + 1);
}

void multiply(const std::vector<double>& in, std::vector<double>& out) {
    for (std::size_t row = 0; row < out.size(); ++row) {
        double sum = 0.0;
        for (std::size_t col = 0; col < in.size(); ++col) {
            sum += matrix_entry(row, col) * in[col];
        }
        out[row] = sum;
    }
}

void multiply_transpose(const std::vector<double>& in, std::vector<double>& out) {
    for (std::size_t row = 0; row < out.size(); ++row) {
        double sum = 0.0;
        for (std::size_t col = 0; col < in.size(); ++col) {
            sum += matrix_entry(col, row) * in[col];
        }
        out[row] = sum;
    }
}

void multiply_ata(const std::vector<double>& in, std::vector<double>& out, std::vector<double>& intermediate) {
    multiply(in, intermediate);
    multiply_transpose(intermediate, out);
}

}  // namespace

int main() {
    std::vector<double> u(size, 1.0);
    std::vector<double> v(size, 0.0);
    std::vector<double> intermediate(size, 0.0);
    for (int i = 0; i < 10; ++i) {
        multiply_ata(u, v, intermediate);
        multiply_ata(v, u, intermediate);
    }
    double uv = 0.0;
    double vv = 0.0;
    for (std::size_t i = 0; i < size; ++i) {
        uv += u[i] * v[i];
        vv += v[i] * v[i];
    }
    std::cout << std::fixed << std::setprecision(9) << std::sqrt(uv / vv) << '\n' << u[0] << '\n';
}
