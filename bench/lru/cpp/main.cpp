// LRU cache benchmark: a std::unordered_map from key to a node's index, the nodes a doubly
// linked list in a std::vector, most recently used at the head. (A std::list of entries with
// std::list::splice is the other ordinary form; it took about 8% more CPU time.)
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <limits>
#include <optional>
#include <unordered_map>
#include <vector>

namespace {

// A cache of at most `capacity` entries that evicts the least recently used.
class LruCache {
public:
    explicit LruCache(std::size_t capacity) : capacity_(capacity) {
        nodes_.reserve(capacity);
        index_.reserve(capacity);
    }

    std::size_t size() const { return nodes_.size(); }

    // The value of `key`, which becomes the most recently used.
    std::optional<std::uint64_t> get(std::uint64_t key) {
        auto it = index_.find(key);
        if (it == index_.end()) {
            return std::nullopt;
        }
        move_to_front(it->second);
        return nodes_[it->second].value;
    }

    // Sets the value of `key`; when the cache is full, a new key takes the slot of the least
    // recently used.
    void put(std::uint64_t key, std::uint64_t value) {
        if (auto it = index_.find(key); it != index_.end()) {
            nodes_[it->second].value = value;
            move_to_front(it->second);
            return;
        }
        std::size_t i;
        if (nodes_.size() < capacity_) {
            i = nodes_.size();
            nodes_.push_back({key, value, none, none});
        } else {
            i = tail_;
            unlink(i);
            index_.erase(nodes_[i].key);
            nodes_[i].key = key;
            nodes_[i].value = value;
        }
        index_.emplace(key, i);
        push_front(i);
    }

private:
    static constexpr std::size_t none = std::numeric_limits<std::size_t>::max();

    struct Node {
        std::uint64_t key;
        std::uint64_t value;
        std::size_t prev;
        std::size_t next;
    };

    void move_to_front(std::size_t i) {
        if (head_ != i) {
            unlink(i);
            push_front(i);
        }
    }

    void unlink(std::size_t i) {
        const Node& node = nodes_[i];
        if (node.prev != none) {
            nodes_[node.prev].next = node.next;
        } else {
            head_ = node.next;
        }
        if (node.next != none) {
            nodes_[node.next].prev = node.prev;
        } else {
            tail_ = node.prev;
        }
    }

    void push_front(std::size_t i) {
        nodes_[i].prev = none;
        nodes_[i].next = head_;
        if (head_ != none) {
            nodes_[head_].prev = i;
        } else {
            tail_ = i;
        }
        head_ = i;
    }

    std::size_t capacity_;
    std::vector<Node> nodes_;
    std::unordered_map<std::uint64_t, std::size_t> index_;
    std::size_t head_ = none;  // most recently used
    std::size_t tail_ = none;  // least recently used
};

// The suite's generator.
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

}  // namespace

// 10 million operations on a cache of 100,000: 70% gets, 30% puts, keys uniform below 200,000.
// Each operation draws its key, then its kind; a put stores the operation's number.
// Checksum: hits + sum of the values found + entries left.
int main() {
    constexpr std::size_t capacity = 100'000;
    constexpr std::uint32_t keys = 200'000;
    constexpr std::uint64_t ops = 10'000'000;
    Xorshift32 prng(2463534242);
    LruCache cache(capacity);
    std::uint64_t hits = 0;
    std::uint64_t found = 0;
    for (std::uint64_t i = 0; i < ops; ++i) {
        std::uint64_t key = prng.next() % keys;
        if (prng.next() % 10 < 7) {
            if (auto value = cache.get(key)) {
                hits += 1;
                found += *value;
            }
        } else {
            cache.put(key, i);
        }
    }
    std::cout << hits + found + cache.size() << '\n';
}
