// The map benchmark in C++: N random 64-bit keys put into a std::unordered_map (the standard
// library's std::hash), 2N lookups of which half miss, half of the keys removed, then every key
// looked up again.
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <unordered_map>
#include <vector>

namespace {

constexpr std::size_t key_count = 2'000'000;

// xorshift32, the generator every program of the benchmark shares.
class Xorshift {
public:
    std::uint32_t next() {
        state_ ^= state_ << 13;
        state_ ^= state_ >> 17;
        state_ ^= state_ << 5;
        return state_;
    }

    // A 64-bit number from two draws, the high half first.
    std::uint64_t next_u64() {
        std::uint64_t high = next();
        return high << 32 | next();
    }

private:
    std::uint32_t state_ = 2463534242;
};

// What the lookups found: how many hit, and the sum of their values.
struct Tally {
    std::uint64_t hits = 0;
    std::uint64_t found = 0;

    void add(const std::unordered_map<std::uint64_t, std::uint64_t>& map, std::uint64_t key) {
        if (auto it = map.find(key); it != map.end()) {
            hits += 1;
            found += it->second;
        }
    }
};

}  // namespace

int main() {
    Xorshift random;
    std::vector<std::uint64_t> keys;
    keys.reserve(key_count);
    // Each key's value is its top 24 bits, so the sum of the values found stays exact in JS.
    // The map starts empty and grows, as in the other languages.
    std::unordered_map<std::uint64_t, std::uint64_t> map;
    for (std::size_t i = 0; i < key_count; ++i) {
        std::uint64_t key = random.next_u64();
        keys.push_back(key);
        map[key] = key >> 40;
    }

    // Every key, each followed by a fresh random one, which is almost surely not in the map.
    Tally tally;
    for (std::uint64_t key : keys) {
        tally.add(map, key);
        tally.add(map, random.next_u64());
    }

    // The keys at even positions go, and every key is looked for again.
    for (std::size_t i = 0; i < keys.size(); i += 2) {
        map.erase(keys[i]);
    }
    for (std::uint64_t key : keys) {
        tally.add(map, key);
    }

    std::cout << tally.hits + tally.found + map.size() << '\n';
}
