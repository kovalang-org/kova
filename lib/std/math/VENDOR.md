# Vendored C of `std::math`

`musl/` holds musl's libm code for the functions `std::math` calls through `c.h`, `sin` … `pow`, and what they call. Built once with `std`'s C (`-O2 -ffp-contract=off -fno-math-errno`, the build's C compiler and sanitizer), joined into one object whose only global symbols are `c.h`'s `kova_math_*`.

- Release: musl 1.2.5, https://musl.libc.org/releases/musl-1.2.5.tar.gz, fetched 2026-11-21, sha256 `a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4` (1,080,786 bytes), the hash Buildroot's `package/musl/musl.hash` gives, computed there after checking the release's PGP signature; `COPYRIGHT`'s, `f9bc4423732350eb0b3f7ed7e91d530298476f8fec0c6c427a1c04ade22655af`, as theirs too.
- Licence: MIT, musl's `COPYRIGHT` (`musl/COPYRIGHT`, whole). Sun Microsystems' notice (fdlibm, through FreeBSD's msun) is kept in the 16 files that carry it, Arm Limited's (SPDX MIT) in the 13 that carry it; the rest carry none, and are under `COPYRIGHT`'s.

Files, all from `src/math/` but `libm.h`:

| Here | What |
|---|---|
| `sin.c cos.c tan.c asin.c acos.c atan.c atan2.c sinh.c cosh.c tanh.c asinh.c acosh.c atanh.c exp.c exp2.c expm1.c log.c log2.c log10.c log1p.c cbrt.c hypot.c pow.c` | the 23 functions of `c.h` |
| `__sin.c __cos.c __tan.c __rem_pio2.c __rem_pio2_large.c` | the trigonometric kernels and the reduction by π/2 (Payne–Hanek past 2^20·π/2) |
| `__expo2.c` | `exp(x) / 2` for `sinh` and `cosh` past `log(DBL_MAX)` |
| `scalbn.c floor.c` | called by `__rem_pio2_large` |
| `exp_data.c/.h log_data.c/.h log2_data.c/.h pow_data.c/.h` | ARM's tables of `exp` and `exp2`, `log`, `log2`, `pow` |
| `__math_xflow.c __math_oflow.c __math_uflow.c __math_divzero.c __math_invalid.c` | the special results: an infinity, a zero, a NaN, made by arithmetic (no `errno`) |
| `libm.h` | ours: `src/internal/libm.h` trimmed, below |
| `COPYRIGHT` | the release's |

40 `.c` files, 4,170 lines (4,166 as released, `acosh.c` below); 5 headers, 258 (`libm.h` 154).

## Local changes

1. **`libm.h` is ours**, from musl's `src/internal/libm.h`: its `long double` (`ldshape`), `float` and other functions' declarations gone; with, in place of musl's `<math.h>` and `<features.h>`, which no source here includes any more: `double_t` (`double`; `#error` unless `FLT_EVAL_METHOD` is 0), `hidden`, `INFINITY`, and `isnan`, `fabs`, `sqrt` as the C compiler's builtins, each exact (glibc's `isnan` is a call of `__fpclassifyl` under clang `-O0`; `sqrt` one instruction under `-fno-math-errno`); `TOINT_INTRINSICS` 0 (the portable path); `#undef __FP_FAST_FMA`, so `log`, `log2` and `pow` never take the path with `fma` they take where the C compiler says the target has one (`-mfma`, `-march=x86-64-v3`), which gives other bits; `FORCE_EVAL` for `float` and `double` only; GCC's `-Wparentheses` and `-Wmaybe-uninitialized` off, which musl's code trips under `-Wall -Wextra -Werror`; and `#include "../c.h"`, so the C compiler checks each definition against its declaration there.
2. **Includes:** `#include <math.h>` and `#include <features.h>` read `#include "libm.h"`.
3. **Names:** each function and table with external linkage takes a prefix, everywhere in the text, comments too: the 23 of `c.h` `kova_math_` (`kova_math_sin`), the rest `kova__math_` (`kova__math___sin`, `kova__math_floor`, `kova__math___exp_data`), the module's own namespace, which no other C defines (`math_names.h`). So no C compiler takes a definition or a call for its own `sin` or `floor`: GCC folds a call with a constant argument by its declared name at every `-O`, and by symbol at `-O2`, clang by symbol from `-O1`, each by its own library or MPFR, so a call left as `sin(1.0)` would print other digits in a release build than in a test. The object defines no name of the C library's and calls none: `nm` lists no undefined symbol but each other's.

4. **`acosh.c`:** a negative `x` returns `kova__math___math_invalid(x)`, a NaN, before the cases: for some `x` in [-2^26, -2] (a quarter of them) musl's second case takes the `log` of a positive number and returns it, as `acosh(-0x1.34e729fd08086p+21)`, 8.23 (Gladman et al., "Accuracy of Mathematical Functions", 2026, its notes on musl):

   ```diff
   	/* x < 1 domain error is handled in the called functions */
   +	/* kova: but a negative x here, as for some in [-0x1p26, -2] the second case below
   +	   takes the log of a positive number, where a NaN is due */
   +	if (u.i >> 63)
   +		return kova__math___math_invalid(x);
   ```

Nothing else is edited. 2 and 3 are this script, which any number of runs leaves as one does; 4 is applied after it, by hand. Run the script from the destination directory:

```sh
M=/path/to/musl-1.2.5/src/math   # the release unpacked
for f in *.c exp_data.h log_data.h log2_data.h pow_data.h; do cp "$M/$f" .; done
sed -i -E \
  -e 's|#include <(math\|features)\.h>|#include "libm.h"|' \
  -e 's/\b(sin|cos|tan|asin|acos|atan|atan2|sinh|cosh|tanh|asinh|acosh|atanh|exp|exp2|expm1|log|log2|log10|log1p|cbrt|hypot|pow)\b/kova_math_\1/g' \
  -e 's/\b(__sin|__cos|__tan|__rem_pio2|__rem_pio2_large|__expo2|scalbn|floor|__math_xflow|__math_oflow|__math_uflow|__math_divzero|__math_invalid|__exp_data|__log_data|__log2_data|__pow_log_data)\b/kova__math_\1/g' \
  *.c *.h
```

musl builds itself with `-ffreestanding -fexcess-precision=standard -frounding-math -fno-strict-aliasing`; here none: the names (3) keep the C compiler's builtins away, as `-ffreestanding` does there; `double_t` is `double`, where excess precision can't arise; Kova rounds to nearest only, where `-frounding-math` changes no value; and the code reads a float's bits through unions, which GCC and clang define. Measured: the same bits from gcc 15 at `-O0`, `-O2`, `-O3 -march=x86-64-v3` and `-O2 -mfma`, and clang 21 at `-O0`, `-O2`, `-O2 -march=x86-64-v3` and `-O3 -march=native`, on a million inputs a function (2026-11-21). A program's link keeps only what it calls: one that prints `math::pow(2.0, 0.5)` is 9,704 bytes larger with gcc than one that prints `math::sqrt(2.0)` (89,304 against 79,600; text 69,423 against 58,615), 13,960 with clang (36,648 against 22,688), `--release`.

To add a function: its file, then each it calls (`nm` of its object lists them undefined), the names into the script's lists, declare it in `c.h`, list the C files in the standard library's `[c] sources`, and add expected output bits to the math tests. Check GCC and Clang in development and release builds.
