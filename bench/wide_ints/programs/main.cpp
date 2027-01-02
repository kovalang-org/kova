#include <intx/intx.hpp>
#include <array>
#include <cstdlib>
#include <iostream>
#include <string_view>
#include <vector>

using U = unsigned __int128;
using Word = intx::uint256;

U add(U x, U y) {
    U z;
    if (__builtin_add_overflow(x, y, &z)) std::abort();
    return z;
}

U mul(U x, U y) {
    U z;
    if (__builtin_mul_overflow(x, y, &z)) std::abort();
    return z;
}

struct Line {
    uint64_t cents;
    uint16_t quantity, tax_bps;
    bool voided;

    U charge() const { return mul(mul(cents, quantity), add(10000, tax_bps)); }
};

U invoices(uint64_t seed, size_t rounds) {
    std::vector<Line> lines;
    for (size_t i = 0; i < 1024; ++i)
        lines.push_back({seed + i, uint16_t(i % 19 + 1), uint16_t(i % 7 * 100), i % 23 == 0});
    U total = 0;
    for (size_t r = 0; r < rounds; ++r) {
        auto& cents = lines[r % 1024].cents;
        if (++cents == 0) std::abort();
        for (auto& line : lines)
            if (!line.voided) total = add(total, line.charge());
    }
    return total;
}

struct Page {
    Word region, active, deleted;
    Word visible() const { return region & active & ~deleted; }
};

Word bitmap(uint64_t seed, size_t rounds) {
    std::vector<Page> pages;
    Word x = seed;
    for (size_t i = 0; i < 1024; ++i) {
        x = x * 6364136223846793005ULL + 1;
        pages.push_back({x, x ^ (x << 13), x >> 9});
    }
    Word digest = 0;
    for (size_t r = 0; r < rounds; ++r) {
        pages[r % 1024].deleted |= Word{1} << (r % 256);
        for (auto& page : pages) {
            auto mask = page.visible();
            if (mask != 0) digest += mask;
        }
    }
    return digest;
}

struct Grant {
    uint32_t cliff;
    uint64_t rate;
    U paid;
    U vested(uint32_t height) const {
        if (height < cliff) return 0;
        return mul(add(height - cliff, 1), rate);
    }
};

U vesting(uint64_t seed, size_t rounds) {
    std::vector<Grant> grants;
    for (uint32_t i = 0; i < 1024; ++i) grants.push_back({i, seed + i, 0});
    U sent = 0;
    for (size_t r = 0; r < rounds; ++r) {
        for (auto& g : grants) {
            auto due = g.vested(r);
            if (due > g.paid) {
                sent = add(sent, due - g.paid);
                g.paid = due;
            }
        }
    }
    return sent;
}

Word execute(const std::vector<uint8_t>& code, Word input) {
    std::array<Word, 16> stack{};
    stack[0] = input;
    size_t top = 0, pc = 0;
    while (pc < code.size()) {
        auto op = code.at(pc++);
        switch (op) {
        case 0x60: stack.at(++top) = code.at(pc++); break;
        case 0x80: stack.at(top + 1) = stack.at(top); ++top; break;
        case 1: case 2: case 0x18: {
            auto rhs = stack.at(top--);
            if (op == 1) stack.at(top) += rhs;
            else if (op == 2) stack.at(top) *= rhs;
            else stack.at(top) ^= rhs;
            break;
        }
        default: std::abort();
        }
    }
    return stack.at(top);
}

Word evm(uint64_t seed, size_t rounds) {
    std::vector<uint8_t> code;
    for (uint8_t i = 0; i < 128; ++i)
        code.insert(code.end(), {0x80, 0x60, 34, 2, 0x60, i, 1, 0x18});
    Word result = seed;
    for (size_t r = 0; r < rounds; ++r) result = execute(code, result);
    return result;
}

Word widen(U x) { return Word{uint64_t(x), uint64_t(x >> 64)}; }

int main(int argc, char** argv) {
    if (argc != 4) return 2;
    std::string_view name = argv[1];
    auto seed = std::stoull(argv[2]), rounds = std::stoull(argv[3]);
    Word result;
    if (name == "invoices") result = widen(invoices(seed, rounds));
    else if (name == "bitmap") result = bitmap(seed, rounds);
    else if (name == "vesting") result = widen(vesting(seed, rounds));
    else if (name == "evm") result = evm(seed, rounds);
    else return 2;
    std::cout << intx::to_string(result) << '\n';
}
