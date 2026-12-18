package himalayacli

import "testing"

func TestUIDSet(t *testing.T) {
	for want, in := range map[string][]uint64{
		"1:3,7,9:10": {10, 1, 3, 2, 9, 7},
		"5":          {5},
		"4:5":        {5, 4, 5},
		"":           nil,
	} {
		if got := UIDSet(in); got != want {
			t.Errorf("UIDSet(%v) = %q, want %q", in, got, want)
		}
	}
}
