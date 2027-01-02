#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <string_view>
#ifdef INTX
#include <intx/intx.hpp>
using Small = intx::uint128;
using Large = intx::uint256;
using Signed = intx::int128;
#else
using Small = unsigned __int128;
using Large = unsigned _BitInt(256);
using Signed = __int128;
#endif
using namespace std;

template <class T> struct Record {
  T a, b, d;
};
template <class T> using Bank = array<Record<T>, 256>;

template <bool Mod, class T> T product(T a, T b, T d) {
#ifdef INTX
  if constexpr (Mod && sizeof(T) == 32)
    return intx::mulmod(a, b, d);
  auto result = intx::udivrem(intx::umul(a, b), d);
  if constexpr (Mod)
    return result.rem;
  return static_cast<T>(result.quot);
#else
  using Wide = unsigned _BitInt(sizeof(T) * 16);
  Wide p = Wide(a) * b;
  return Mod ? T(p % d) : T(p / d);
#endif
}

template <char Op, class T> T checked(T x, T y) {
  T result;
#ifdef INTX
  if constexpr (Op == '+') {
    auto sum = intx::addc(x, y);
    if (sum.carry)
      abort();
    result = sum.value;
  }
  if constexpr (Op == '-') {
    auto diff = intx::subc(x, y);
    if (diff.carry)
      abort();
    result = diff.value;
  }
  if constexpr (Op == '*') {
    auto p = intx::umul(x, y);
    if (p >> (sizeof(T) * 8))
      abort();
    result = static_cast<T>(p);
  }
#else
  if constexpr (Op == '+') {
    if (__builtin_add_overflow(x, y, &result))
      abort();
  }
  if constexpr (Op == '-') {
    if (__builtin_sub_overflow(x, y, &result))
      abort();
  }
  if constexpr (Op == '*') {
    using Wide = unsigned _BitInt(sizeof(T) * 16);
    Wide p = Wide(x) * y;
    if (p >> (sizeof(T) * 8))
      abort();
    result = T(p);
  }
#endif
  return result;
}

template <int Base, class T> T text(T x) {
#ifdef INTX
  auto s = intx::to_string(x, Base);
  if constexpr (Base == 16)
    return intx::from_string<T>("0x" + s) + T(s.size());
  return intx::from_string<T>(s) + T(s.size());
#else
  // No standard conversion for extended types. Use word-sized digit groups.
  constexpr uint64_t radix = Base == 10 ? 10000000000000000000ULL : 1ULL << 60;
  constexpr int digits = Base == 10 ? 19 : 15;
  char buf[80];
  auto end = buf + 80, p = end;
  do {
    auto tail = uint64_t(x % radix);
    x /= radix;
    for (int i = 0; i < digits; ++i) {
      *--p = "0123456789abcdef"[tail % Base];
      tail /= Base;
      if (!tail && !x)
        break;
    }
  } while (x);
  auto n = end - p;
  for (; p != end; ++p)
    x = x * Base + (*p <= '9' ? *p - '0' : *p - 'a' + 10);
  return x + n;
#endif
}

template <class T> void trace(uint64_t &h, T x) {
  h *= 33;
  for (int i = 0; i < sizeof(T) * 8; i += 64)
    h += uint64_t(x >> i);
}

Small ledger(const Bank<Small> &bank, int count) {
  uint64_t h = 0;
  Small state = 0;
  while (count--) {
    Signed total = 0, units = 0;
    for (auto [a, b, d] : bank) {
      Signed price = Signed(int64_t(uint64_t(a))) * 1000000 +
                     Signed(uint64_t(state) & 65535);
      total += price * Signed(b);
      units += Signed(b);
    }
    state = Small(total) ^ Small(total / units);
    trace(h, state);
  }
  return state ^ h;
}
Large swaps(const Bank<Large> &bank, int count) {
  uint64_t h = 0;
  Large left = Large(1000000000000000000ULL) * 1000000000, right = left * 2;
  while (count--)
    for (auto [a, b, d] : bank) {
      auto paid = a * 997;
      auto out = product<false>(paid, right, left * 1000 + paid);
      right -= out;
      left += a;
      swap(left, right);
      trace(h, left ^ right);
    }
  return left ^ right ^ h;
}
Large evm(const Bank<Large> &bank, int count) {
  unsigned char code[21];
  if (fread(code, 1, sizeof(code), stdin) != sizeof(code))
    abort();
  int depth = 0;
  for (auto op : code) {
    if (op > 10)
      abort();
    depth += (op <= 2 || op == 10) ? 1 : (op == 7 ? -2 : -1);
    if (depth < 0 || depth >= 4)
      abort();
  }
  uint64_t h = 0;
  Large s[4] = {};
  while (count--)
    for (auto [a, b, d] : bank) {
      int i = 0;
      for (auto op : code)
        switch (op) {
        case 0:
          s[++i] = a;
          break;
        case 1:
          s[++i] = b;
          break;
        case 2:
          s[++i] = d;
          break;
        case 3:
          --i;
          s[i] += s[i + 1];
          break;
        case 4:
          --i;
          s[i] *= s[i + 1];
          break;
        case 5:
          --i;
          s[i] /= s[i + 1];
          break;
        case 6:
          --i;
          s[i] %= s[i + 1];
          break;
        case 7:
          i -= 2;
          s[i] = product<true>(s[i], s[i + 1], s[i + 2]);
          break;
        case 8:
          --i;
          s[i] <<= uint64_t(s[i + 1]) & 255;
          break;
        case 9:
          --i;
          s[i] = Large(s[i] < s[i + 1]);
          break;
        case 10:
          s[++i] = 1;
          break;
        default:
          abort();
        }
      trace(h, s[0]);
    }
  return s[0] ^ h;
}

template <class T, int Chains> void run(string_view op, int count) {
  Bank<T> bank;
  if (fread(&bank, 1, sizeof(bank), stdin) != sizeof(bank))
    abort();
  constexpr int bits = sizeof(T) * 8;
  T state[Chains] = {};
  auto loop = [&](auto step) {
    uint64_t h[Chains] = {};
    while (count--)
      for (int i = 0; i < 256; ++i) {
        auto &x = state[i % Chains];
        auto [a, b, d] = bank[i];
        x = step(x ^ a, b, d);
        trace(h[i % Chains], x);
      }
    for (int i = 0; i < Chains; ++i)
      state[i] ^= h[i];
  };
#ifdef INTX
  using S = intx::sint<bits>;
#else
  using S = _BitInt(bits);
#endif
  // Two's-complement wrapping arithmetic uses unsigned operations, avoiding C++ signed overflow.
  if (op == "sshift")
    loop([](T x, T b, T) { return T(S(x) >> (uint64_t(b) & (bits - 1))); });
  else if (op == "sless")
    loop([](T x, T b, T) { return T(0) - T(S(x) < S(b)); });
  else if (op == "sdiv")
    loop([](T x, T b, T) { return T(S(x) / S(b)); });
  else if (op == "smuldiv")
    loop([](T x, T b, T d) {
#ifdef INTX
      auto magnitude = [](T v) { return S(v) < 0 ? -v : v; };
      auto q = product<false>(magnitude(x), magnitude(b), magnitude(d));
      return S(x ^ b ^ d) < 0 ? -q : q;
#else
      using W = _BitInt(2 * bits);
      return T(W(S(x)) * S(b) / S(d));
#endif
    });
  else if (op == "add" || op == "sadd")
    loop([](T x, T b, T) { return x + b; });
  else if (op == "sub" || op == "ssub")
    loop([](T x, T b, T) { return x - b; });
  else if (op == "mul" || op == "smul")
    loop([](T x, T b, T) { return x * b; });
  else if (op == "shift")
    loop([](T x, T b, T) { return x << (uint64_t(b) & (bits - 1)); });
  else if (op == "less")
    loop([](T x, T b, T) { return T(0) - T(x < b); });
  else if (op.starts_with("div"))
    loop([](T x, T b, T) { return x / b; });
  else if (op == "muldiv")
    loop([](T x, T b, T d) { return product<false>(x, b, d); });
  else if (op == "mulmod")
    loop([](T x, T b, T d) { return product<true>(x, b, d); });
  else if (op == "checked_add")
    loop([](T x, T b, T) { return checked<'+'>(x >> 1, b); });
  else if (op == "checked_sub")
    loop([](T x, T b, T) { return checked<'-'>(x | (T(1) << (bits - 1)), b); });
  else if (op == "checked_mul")
    loop([](T x, T b, T) { return checked<'*'>(x >> (bits / 2), b); });
  else if (op == "decimal")
    loop([](T x, T, T) { return text<10>(x); });
  else if (op == "hex")
    loop([](T x, T, T) { return text<16>(x); });
  else if constexpr (bits == 128)
    state[0] = ledger(bank, count);
  else
    state[0] = op == "swap" ? swaps(bank, count) : evm(bank, count);
  uint64_t hash = 14695981039346656037ULL;
  for (T x : state)
    for (int i = 0; i < bits; i += 64)
      hash = (hash ^ uint64_t(x >> i)) * 1099511628211ULL;
  printf("%lu\n", hash);
}
int main(int argc, char **argv) {
  if (argc != 5)
    return 2;
  int bits = atoi(argv[2]), chains = atoi(argv[3]), count = atoi(argv[4]);
  if (bits == 128)
    (chains == 1 ? run<Small, 1> : run<Small, 4>)(argv[1], count);
  else
    (chains == 1 ? run<Large, 1> : run<Large, 4>)(argv[1], count);
}
