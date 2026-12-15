// Sort records by score, then id, with std::ranges::sort and a comparison function.
#include <algorithm>
#include <cstdint>
#include <iostream>
#include <tuple>
#include <vector>

namespace {

constexpr std::uint32_t count = 10'000'000;
constexpr std::uint32_t scores = 1'000'000;

// A record to sort: its place in the input, and a score with many ties.
struct Record {
    std::uint32_t id;
    std::uint32_t score;
};

// Marsaglia's xorshift32: the same numbers, from the same seed, in every language.
class Xorshift32 {
public:
    explicit Xorshift32(std::uint32_t seed) : state_(seed) {}

    std::uint32_t next() {
        state_ ^= state_ << 13;
        state_ ^= state_ >> 17;
        state_ ^= state_ << 5;
        return state_;
    }

private:
    std::uint32_t state_;
};

// A polynomial hash of the ids in vector order, modulo a prime: below 2^53.
std::uint64_t checksum(const std::vector<Record>& records) {
    std::uint64_t hash = 0;
    for (const Record& r : records) {
        hash = (hash * 31 + r.id) % 1'000'000'007;
    }
    return hash;
}

}  // namespace

int main() {
    Xorshift32 random(2463534242);
    std::vector<Record> records;
    records.reserve(count);
    for (std::uint32_t id = 0; id < count; ++id) {
        records.push_back({id, random.next() % scores});
    }
    std::ranges::sort(records, [](const Record& a, const Record& b) {
        return std::tie(a.score, a.id) < std::tie(b.score, b.id);
    });
    std::cout << checksum(records) << '\n';
}
