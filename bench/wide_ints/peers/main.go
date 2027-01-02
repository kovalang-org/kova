package main

import (
	"encoding/binary"
	"fmt"
	"github.com/holiman/uint256"
	"math/bits"
	"os"
	"strconv"
)

type U = uint256.Int
type pair struct{ Lo, Hi uint64 }

func (x pair) wide() U         { return U{x.Lo, x.Hi} }
func narrow(x U) pair          { return pair{x[0], x[1]} }
func (x pair) xor(b pair) pair { return pair{x.Lo ^ b.Lo, x.Hi ^ b.Hi} }
func (x pair) add(b pair, check bool) pair {
	lo, c := bits.Add64(x.Lo, b.Lo, 0)
	hi, c := bits.Add64(x.Hi, b.Hi, c)
	if check && c != 0 {
		panic("overflow")
	}
	return pair{lo, hi}
}
func (x pair) sub(b pair, check bool) pair {
	lo, c := bits.Sub64(x.Lo, b.Lo, 0)
	hi, c := bits.Sub64(x.Hi, b.Hi, c)
	if check && c != 0 {
		panic("overflow")
	}
	return pair{lo, hi}
}
func (x pair) mul(b pair) pair {
	hi, lo := bits.Mul64(x.Lo, b.Lo)
	return pair{lo, hi + x.Hi*b.Lo + x.Lo*b.Hi}
}
func (x pair) less(b pair) bool { return x.Hi < b.Hi || x.Hi == b.Hi && x.Lo < b.Lo }
func (x pair) div(b pair) pair {
	if b.Hi == 0 {
		hi, r := bits.Div64(0, x.Hi, b.Lo)
		lo, _ := bits.Div64(r, x.Lo, b.Lo)
		return pair{lo, hi}
	}
	// Divide by the normalised high word and correct the estimate by at most one.
	if x.less(b) {
		return pair{}
	}
	s := bits.LeadingZeros64(b.Hi)
	v := b.Hi<<s | b.Lo>>(64-s)
	q, _ := bits.Div64(x.Hi>>(64-s), x.Hi<<s|x.Lo>>(64-s), v)
	hi, lo := bits.Mul64(b.Lo, q)
	top, mid := bits.Mul64(b.Hi, q)
	hi, c := bits.Add64(hi, mid, 0)
	if top|c != 0 || x.less(pair{lo, hi}) {
		q--
	}
	return pair{q, 0}
}
func (x pair) magnitude() pair {
	if int64(x.Hi) < 0 {
		return pair{}.sub(x, false)
	}
	return x
}
func (x pair) signedDiv(b pair) pair {
	if int64(x.Hi) < 0 {
		return pair{}.sub(pair{}.sub(x, false).div(b), false)
	}
	return x.div(b)
}
func trace(h uint64, x *U) uint64 {
	return h*33 + x[0] + x[1] + x[2] + x[3]
}
func ledger(bank *[256][3]pair, count int) pair {
	var h uint64
	var state pair
	for range count {
		var total, units pair
		for _, r := range bank {
			price := pair{r[0].Lo, uint64(int64(r[0].Lo) >> 63)}.mul(pair{Lo: 1000000}).add(pair{Lo: state.Lo & 65535}, false)
			total = total.add(price.mul(r[1]), false)
			units = units.add(r[1], false)
		}
		state = total.xor(total.signedDiv(units))
		h = h*33 + state.Lo + state.Hi
	}
	state.Lo ^= h
	return state
}
func text(x U, hex bool) U {
	var err error
	var n int
	if hex {
		s := x.Hex()
		n = len(s) - 2
		err = x.SetFromHex(s)
	} else {
		s := x.Dec()
		n = len(s)
		err = x.SetFromDecimal(s)
	}
	if err != nil {
		panic(err)
	}
	x.AddUint64(&x, uint64(n))
	return x
}
func read(x any) {
	if err := binary.Read(os.Stdin, binary.LittleEndian, x); err != nil {
		panic(err)
	}
}
func small(op string, count, chains int) []uint64 {
	var bank [256][3]pair
	read(&bank)
	var history [4]uint64
	var state [4]pair
	// Range over the records with the operation selected outside the loop.
	inputs := func(yield func(*pair, *[3]pair) bool) {
		for range count {
			for i := range bank {
				j := i & (chains - 1)
				x := &state[j]
				*x = x.xor(bank[i][0])
				if !yield(x, &bank[i]) {
					return
				}
				history[j] = history[j]*33 + x.Lo + x.Hi
			}
		}
	}
	switch op {
	case "ledger":
		state[0] = ledger(&bank, count)
	case "add", "sadd":
		for x, r := range inputs {
			*x = x.add(r[1], false)
		}
	case "sub", "ssub":
		for x, r := range inputs {
			*x = x.sub(r[1], false)
		}
	case "mul", "smul":
		for x, r := range inputs {
			*x = x.mul(r[1])
		}
	case "sshift":
		for x, r := range inputs {
			n := r[1].Lo & 127
			hi := int64(x.Hi)
			if n >= 64 {
				*x = pair{uint64(hi >> (n - 64)), uint64(hi >> 63)}
			} else {
				*x = pair{x.Lo>>n | x.Hi<<(64-n), uint64(hi >> n)}
			}
		}
	case "sless":
		for x, r := range inputs {
			b := r[1]
			if int64(x.Hi) < int64(b.Hi) || x.Hi == b.Hi && x.Lo < b.Lo {
				*x = pair{^uint64(0), ^uint64(0)}
			} else {
				*x = pair{}
			}
		}
	case "sdiv":
		for x, r := range inputs {
			q := x.magnitude().div(r[1].magnitude())
			if int64(x.Hi^r[1].Hi) < 0 {
				q = pair{}.sub(q, false)
			}
			*x = q
		}
	case "smuldiv":
		for x, r := range inputs {
			a, b, d := x.magnitude().wide(), r[1].magnitude().wide(), r[2].magnitude().wide()
			a.Mul(&a, &b).Div(&a, &d)
			if int64(x.Hi^r[1].Hi^r[2].Hi) < 0 {
				a.Neg(&a)
			}
			*x = narrow(a)
		}
	case "shift":
		for x, r := range inputs {
			n := r[1].Lo & 127
			if n >= 64 {
				*x = pair{0, x.Lo << (n - 64)}
			} else {
				*x = pair{x.Lo << n, x.Hi<<n | x.Lo>>(64-n)}
			}
		}
	case "less":
		for x, r := range inputs {
			if x.less(r[1]) {
				*x = pair{^uint64(0), ^uint64(0)}
			} else {
				*x = pair{}
			}
		}
	case "div64", "div128":
		for x, r := range inputs {
			*x = x.div(r[1])
		}
	case "muldiv":
		for x, r := range inputs {
			a, b, d := x.wide(), r[1].wide(), r[2].wide()
			a.Mul(&a, &b).Div(&a, &d)
			*x = narrow(a)
		}
	case "mulmod":
		for x, r := range inputs {
			a, b, d := x.wide(), r[1].wide(), r[2].wide()
			a.Mul(&a, &b).Mod(&a, &d)
			*x = narrow(a)
		}
	case "checked_add":
		for x, r := range inputs {
			*x = pair{x.Lo>>1 | x.Hi<<63, x.Hi >> 1}.add(r[1], true)
		}
	case "checked_sub":
		for x, r := range inputs {
			x.Hi |= 1 << 63
			*x = x.sub(r[1], true)
		}
	case "checked_mul":
		for x, r := range inputs {
			hi, lo := bits.Mul64(x.Hi, r[1].Lo)
			top, mid := bits.Mul64(x.Hi, r[1].Hi)
			hi, c := bits.Add64(hi, mid, 0)
			if top|c != 0 {
				panic("overflow")
			}
			*x = pair{lo, hi}
		}
	case "decimal", "hex":
		for x := range inputs {
			*x = narrow(text(x.wide(), op == "hex"))
		}
	default:
		panic(op)
	}
	for i := range chains {
		state[i].Lo ^= history[i]
	}
	var words []uint64
	for _, x := range state[:chains] {
		words = append(words, x.Lo, x.Hi)
	}
	return words
}
func swaps(bank *[256][3]U, count int) U {
	var h uint64
	var left, right, paid, out, den U
	left.Mul(uint256.NewInt(1000000000000000000), uint256.NewInt(1000000000))
	right.Add(&left, &left)
	for range count {
		for i := range bank {
			a := &bank[i][0]
			paid.Mul(a, uint256.NewInt(997))
			den.Mul(&left, uint256.NewInt(1000)).Add(&den, &paid)
			out.MulDivOverflow(&paid, &right, &den)
			right.Sub(&right, &out)
			left.Add(&left, a)
			left, right = right, left
			h = trace(h, out.Xor(&left, &right))
		}
	}
	left[0] ^= h
	return *left.Xor(&left, &right)
}
func evm(bank *[256][3]U, count int) U {
	var code [21]byte
	read(&code)
	var h uint64
	var s [4]U
	for range count {
		for k := range bank {
			i := 0
			for _, op := range code {
				switch op {
				case 0, 1, 2:
					i++
					s[i] = bank[k][op]
				case 10:
					i++
					s[i].SetUint64(1)
				case 7:
					i -= 2
					s[i].MulMod(&s[i], &s[i+1], &s[i+2])
				default:
					i--
					x, y := &s[i], &s[i+1]
					switch op {
					case 3:
						x.Add(x, y)
					case 4:
						x.Mul(x, y)
					case 5:
						x.Div(x, y)
					case 6:
						x.Mod(x, y)
					case 8:
						x.Lsh(x, uint(y[0]&255))
					case 9:
						if x.Lt(y) {
							x.SetUint64(1)
						} else {
							x.Clear()
						}
					default:
						panic(op)
					}
				}
			}
			h = trace(h, &s[0])
		}
	}
	s[0][0] ^= h
	return s[0]
}
func large(op string, count, chains int) []uint64 {
	var bank [256][3]U
	read(&bank)
	var history [4]uint64
	var state [4]U
	inputs := func(yield func(*U, *[3]U) bool) {
		for range count {
			for i := range bank {
				j := i & (chains - 1)
				x := &state[j]
				x.Xor(x, &bank[i][0])
				if !yield(x, &bank[i]) {
					return
				}
				history[j] = trace(history[j], x)
			}
		}
	}
	switch op {
	case "swap":
		state[0] = swaps(&bank, count)
	case "evm":
		state[0] = evm(&bank, count)
	case "add", "sadd":
		for x, r := range inputs {
			x.Add(x, &r[1])
		}
	case "sub", "ssub":
		for x, r := range inputs {
			x.Sub(x, &r[1])
		}
	case "mul", "smul":
		for x, r := range inputs {
			x.Mul(x, &r[1])
		}
	case "sshift":
		for x, r := range inputs {
			x.SRsh(x, uint(r[1][0]&255))
		}
	case "sless":
		for x, r := range inputs {
			if x.Slt(&r[1]) {
				x.SetAllOne()
			} else {
				x.Clear()
			}
		}
	case "sdiv":
		for x, r := range inputs {
			x.SDiv(x, &r[1])
		}
	case "smuldiv":
		for x, r := range inputs {
			negative := int64(x[3]^r[1][3]^r[2][3]) < 0
			var b, d U
			x.MulDivOverflow(x.Abs(x), b.Abs(&r[1]), d.Abs(&r[2]))
			if negative {
				x.Neg(x)
			}
		}
	case "shift":
		for x, r := range inputs {
			x.Lsh(x, uint(r[1][0]&255))
		}
	case "less":
		for x, r := range inputs {
			if x.Lt(&r[1]) {
				x.SetAllOne()
			} else {
				x.Clear()
			}
		}
	case "div64", "div128", "div256":
		for x, r := range inputs {
			x.Div(x, &r[1])
		}
	case "muldiv":
		for x, r := range inputs {
			x.MulDivOverflow(x, &r[1], &r[2])
		}
	case "mulmod":
		for x, r := range inputs {
			x.MulMod(x, &r[1], &r[2])
		}
	case "checked_add":
		for x, r := range inputs {
			x.Rsh(x, 1)
			if _, ov := x.AddOverflow(x, &r[1]); ov {
				panic("overflow")
			}
		}
	case "checked_sub":
		for x, r := range inputs {
			x[3] |= 1 << 63
			if _, ov := x.SubOverflow(x, &r[1]); ov {
				panic("overflow")
			}
		}
	case "checked_mul":
		for x, r := range inputs {
			x.Rsh(x, 128)
			if _, ov := x.MulOverflow(x, &r[1]); ov {
				panic("overflow")
			}
		}
	case "decimal", "hex":
		for x := range inputs {
			*x = text(*x, op == "hex")
		}
	default:
		panic(op)
	}
	for i := range chains {
		state[i][0] ^= history[i]
	}
	var words []uint64
	for _, x := range state[:chains] {
		words = append(words, x[:]...)
	}
	return words
}
func main() {
	run := small
	if os.Args[2] == "256" {
		run = large
	}
	chains, _ := strconv.Atoi(os.Args[3])
	count, _ := strconv.Atoi(os.Args[4])
	h := uint64(14695981039346656037)
	for _, x := range run(os.Args[1], count, chains) {
		h = (h ^ x) * 1099511628211
	}
	fmt.Println(h)
}
