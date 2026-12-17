package main

import (
	"encoding/json"
	"os"
	"sort"
	"testing"
)

// orderGolden is test/merge_order.json: the one place the Go side's own
// merge order and the Vim side's are written down together. s:newer() in
// autoload/goda_himalaya/mailbox.vim has to agree with byDateDesc here,
// because a row merged in Vim must land where a re-merge on the Go side
// would have put it -- and nothing else checks that across the two.
type orderGolden struct {
	Envelopes []struct {
		ID      string `json:"id"`
		Account string `json:"account"`
		Mailbox string `json:"mailbox"`
		Date    string `json:"date"`
		At      int64  `json:"at"`
	} `json:"envelopes"`
	Order []string `json:"order"`
}

func TestMergeOrderGolden(t *testing.T) {
	data, err := os.ReadFile("test/merge_order.json")
	if err != nil {
		t.Fatal(err)
	}
	var g orderGolden
	if err := json.Unmarshal(data, &g); err != nil {
		t.Fatal(err)
	}
	envelopes := make([]UnifiedEnvelope, len(g.Envelopes))
	for i, e := range g.Envelopes {
		envelopes[i].ID = e.ID
		envelopes[i].Date = e.Date
		envelopes[i].Account = e.Account
		envelopes[i].Mailbox = e.Mailbox
		envelopes[i].At = e.At
		// The fixture's own At has to be what unified() would compute, or
		// the two sides are comparing different inputs.
		if want := atOf(e.Date); e.At != want {
			t.Fatalf("%s: fixture at = %d, unified() would say %d", e.ID, e.At, want)
		}
	}
	sort.Sort(newByDateDesc(envelopes))
	got := make([]string, len(envelopes))
	for i, e := range envelopes {
		got[i] = e.ID
	}
	if len(got) != len(g.Order) {
		t.Fatalf("byDateDesc gave %v, golden says %v", got, g.Order)
	}
	for i := range got {
		if got[i] != g.Order[i] {
			t.Fatalf("byDateDesc gave %v, golden says %v", got, g.Order)
		}
	}
}

// atOf is unified()'s own At, for a fixture to be checked against.
func atOf(date string) int64 {
	if t := envelopeTime(date); !t.IsZero() {
		return t.Unix()
	}
	return 0
}
