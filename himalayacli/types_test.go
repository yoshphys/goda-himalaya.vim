package himalayacli

import (
	"encoding/json"
	"reflect"
	"testing"
)

func TestEnvelopeFromWire(t *testing.T) {
	const out = `{"envelopes":[{"id":"7","subject":"hi","from":[{"name":"","email":"a@example.com"}],
		"to":[{"name":"B","email":"b@example.com"}],"date":"2026-01-02T03:04:05+09:00",
		"flags":[{"raw":"\\Seen","iana":"seen"},{"raw":"$Label1","iana":""}]}]}`
	var res envelopeListWire
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatal(err)
	}
	got := envelopes(res.Envelopes)
	want := []Envelope{{
		ID:      "7",
		Subject: "hi",
		From:    []Address{{Email: "a@example.com"}},
		To:      []Address{{Name: "B", Email: "b@example.com"}},
		Sender:  "a@example.com",
		Date:    "2026-01-02T03:04:05+09:00",
		Flags:   []string{"seen", "$Label1"},
	}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %+v, want %+v", got, want)
	}
}
