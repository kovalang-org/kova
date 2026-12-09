package commands

import "testing"

func TestHasCodeSuffix(t *testing.T) {
	for _, tc := range []struct {
		s    string
		want bool
	}{
		{"shipped", false},
		{"", false},
		{")", false},
		{"shipped (code abc1234)", true},
		{"(code abc1234)", true},
		{"shipped (code )", true},
		{"shipped (code)", false},
		{"shipped (Code abc1234)", false},
		{"shipped (code abc1234) later", false},
		{"shipped (code abc1234).", false},
		{"shipped (code abc1234)\n", false},
		{"shipped (code (abc1234))", false},
		{"shipped (code abc (x) 1234)", false},
		{"shipped (code abc) 1234)", false},
		{"shipped (code abc( 1234)", false},
		{"left: XLSX (T44) (code abc1234)", true},
		{"(code a) (code b)", true},
		{"(code (code abc1234)", true},
		{"xyz(code abc1234)", true},
	} {
		if got := hasCodeSuffix(tc.s); got != tc.want {
			t.Errorf("hasCodeSuffix(%q) = %v, want %v", tc.s, got, tc.want)
		}
	}
}
