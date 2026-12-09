// The json benchmark: generate a document of user records (~20 MB of text), parse it, walk it
// counting what it holds, and write it back out.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log"
	"strconv"
	"strings"
)

const users = 45_000

const (
	consonants = "bcdfghjklmnprstvz"
	vowels     = "aeiou"
)

var actions = []string{"login", "logout", "purchase", "refund"}

// Random is xorshift32, the generator every version of this benchmark shares.
type Random struct {
	state uint32
}

func (r *Random) Next() uint32 {
	x := r.state
	x ^= x << 13
	x ^= x >> 17
	x ^= x << 5
	r.state = x
	return x
}

// Below draws from 0 to n - 1.
func (r *Random) Below(n uint32) uint32 {
	return r.Next() % n
}

// Between draws from lo to hi - 1.
func (r *Random) Between(lo, hi int64) int64 {
	return lo + int64(r.Below(uint32(hi-lo)))
}

// Cents is an amount of money, a whole number of cents from lo to hi - 1.
func (r *Random) Cents(lo, hi int64) float64 {
	return float64(r.Between(lo, hi)) / 100
}

// Word is a lowercase word of two to four syllables.
func (r *Random) Word() string {
	var b strings.Builder
	syllables := 2 + r.Below(3)
	for range syllables {
		b.WriteByte(consonants[r.Below(17)])
		b.WriteByte(vowels[r.Below(5)])
	}
	return b.String()
}

// Sentence is four to fifteen words and a full stop. A few words are quoted or follow a
// backslash, and a few breaks are a newline or a tab, so the writer has escapes to write.
func (r *Random) Sentence() string {
	var b strings.Builder
	words := 4 + r.Below(12)
	for i := range words {
		if i > 0 {
			switch r.Below(16) {
			case 0:
				b.WriteByte('\n')
			case 1:
				b.WriteByte('\t')
			default:
				b.WriteByte(' ')
			}
		}
		w := r.Word()
		switch r.Below(16) {
		case 0:
			b.WriteString(`"` + w + `"`)
		case 1:
			b.WriteString(`\` + w)
		default:
			b.WriteString(w)
		}
	}
	b.WriteByte('.')
	return b.String()
}

func (r *Random) Address() map[string]any {
	street := fmt.Sprintf("%d %s street", 1+r.Below(9999), r.Word())
	city := r.Word()
	zip := strconv.Itoa(int(10000 + r.Below(90000)))
	lat := float64(r.Between(-9_000_000, 9_000_000)) / 100_000
	lng := float64(r.Between(-18_000_000, 18_000_000)) / 100_000
	return map[string]any{
		"street": street,
		"city":   city,
		"zip":    zip,
		"geo":    map[string]any{"lat": lat, "lng": lng},
	}
}

// Event is something the user did: a purchase or a refund has an amount, anything else a null one.
func (r *Random) Event() map[string]any {
	at := 1_600_000_000 + r.Below(100_000_000)
	action := r.Below(4)
	var amount any // nil is written as null
	if action >= 2 {
		amount = r.Cents(1, 50_000)
	}
	return map[string]any{"at": at, "action": actions[action], "amount": amount}
}

// User is one record. The fields are drawn in the order they are written, as every version does.
func (r *Random) User(id uint32) map[string]any {
	first := r.Word()
	last := r.Word()
	age := 18 + r.Below(60)
	active := r.Below(4) != 0
	score := r.Cents(0, 10_000)
	balance := r.Cents(-1_000_000, 1_000_000)
	var manager any
	if r.Below(4) != 0 {
		manager = 1 + r.Below(id)
	}
	tags := make([]any, r.Below(5))
	for i := range tags {
		tags[i] = r.Word()
	}
	address := r.Address()
	notes := r.Sentence()
	history := make([]any, r.Below(4))
	for i := range history {
		history[i] = r.Event()
	}
	return map[string]any{
		"id":      id,
		"name":    first + " " + last,
		"email":   first + "." + last + "@example.com",
		"age":     age,
		"active":  active,
		"score":   score,
		"balance": balance,
		"manager": manager,
		"tags":    tags,
		"address": address,
		"notes":   notes,
		"history": history,
	}
}

// Stats is what the walk counts. None of it depends on the order of an object's keys or on how
// a float is written, which differ between JSON libraries.
type Stats struct {
	nulls, trues, falses              int64
	numbers, strings, arrays, objects int64
	stringBytes                       int64 // of values and keys
	numberSum                         int64 // of each number cut to an integer
}

func (s *Stats) Add(v any) {
	switch v := v.(type) {
	case nil:
		s.nulls++
	case bool:
		if v {
			s.trues++
		} else {
			s.falses++
		}
	case float64:
		s.numbers++
		s.numberSum += int64(v)
	case string:
		s.strings++
		s.stringBytes += int64(len(v))
	case []any:
		s.arrays++
		for _, item := range v {
			s.Add(item)
		}
	case map[string]any:
		s.objects++
		for key, item := range v {
			s.stringBytes += int64(len(key))
			s.Add(item)
		}
	}
}

// Checksum is each count times its own prime, so two counts that trade places change the sum.
func (s *Stats) Checksum() int64 {
	counts := s.nulls + 3*s.trues + 5*s.falses + 7*s.numbers +
		11*s.strings + 13*s.arrays + 17*s.objects
	return counts + s.stringBytes + s.numberSum
}

func main() {
	r := Random{state: 2463534242}
	records := make([]any, users)
	for i := range records {
		records[i] = r.User(uint32(i + 1))
	}
	text, err := json.Marshal(records)
	if err != nil {
		log.Fatal(err)
	}
	var doc any
	if err := json.Unmarshal(text, &doc); err != nil {
		log.Fatal(err)
	}
	var stats Stats
	stats.Add(doc)
	// Compact output is canonical, so writing what was parsed gives back the same text.
	again, err := json.Marshal(doc)
	if err != nil {
		log.Fatal(err)
	}
	if !bytes.Equal(again, text) {
		log.Fatal("the round trip changed the text")
	}
	fmt.Println(stats.Checksum())
}
