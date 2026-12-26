package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

func TestSplitAddresses(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want []string
	}{
		{"", nil},
		{"  ,  ", nil},
		{"a@example.com", []string{"a@example.com"}},
		{"a@example.com, b@example.com,", []string{"a@example.com", "b@example.com"}},
		{`"Doe, John" <john@example.com>, x@example.com`, []string{`"Doe, John" <john@example.com>`, "x@example.com"}},
		{`"A \"q, uoted\" name" <a@example.com>`, []string{`"A \"q, uoted\" name" <a@example.com>`}},
		{`a@example.com (Doe, John), b@example.com`, []string{"a@example.com (Doe, John)", "b@example.com"}},
		{`山田 太郎 <taro@example.jp>, 花子 <hanako@example.jp>`, []string{"山田 太郎 <taro@example.jp>", "花子 <hanako@example.jp>"}},
	} {
		if got := splitAddresses(tc.in); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("splitAddresses(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestFormatParseRoundTrip(t *testing.T) {
	d := himalayacli.DraftFields{
		From:    "Me <me@example.com>",
		To:      []string{`"Doe, John" <john@example.com>`, "x@example.com"},
		Cc:      []string{"c@example.com"},
		Subject: "Re: hello",
		Body:    "\n\n> quoted\r\n> more\n",
	}
	layout := formatDraft(d)
	if got := layout.Lines[layout.BodyLine-2]; got != "" {
		t.Fatalf("line before BodyLine = %q, want the blank separator", got)
	}
	if got := layout.Lines[layout.BodyLine-1:]; !reflect.DeepEqual(got, []string{"", "", "> quoted", "> more"}) {
		t.Fatalf("body lines = %q", got)
	}
	edit, err := parseDraft(layout.Lines)
	if err != nil {
		t.Fatal(err)
	}
	want := draftEdit{
		To:      d.To,
		Cc:      d.Cc,
		Subject: d.Subject,
		Attach:  []string{},
		Body:    "\n\n> quoted\n> more",
	}
	if !reflect.DeepEqual(edit, want) {
		t.Errorf("parseDraft(formatDraft(d)) = %+v, want %+v", edit, want)
	}
}

func TestFormatDraftEmptyBody(t *testing.T) {
	layout := formatDraft(himalayacli.DraftFields{})
	if layout.BodyLine != len(layout.Lines) || layout.Lines[layout.BodyLine-1] != "" {
		t.Errorf("an empty body should leave exactly one empty body line to put the cursor on: %+v", layout)
	}
}

// A draft with nothing to attach still answers a list for Attach, not
// JSON's null: the Vim side walks it.
func TestParseDraftNoAttachIsAnEmptyList(t *testing.T) {
	for _, in := range []string{"To: a@example.com\n\nbody", "To: a@example.com\nAttach: \n \t\n\nbody"} {
		edit, err := parseDraft(strings.Split(in, "\n"))
		if err != nil {
			t.Fatal(err)
		}
		b, err := json.Marshal(edit)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(b), `"attach":[]`) {
			t.Errorf("parseDraft(%q) = %s, want \"attach\":[]", in, b)
		}
	}
}

func TestParseDraft(t *testing.T) {
	edit, err := parseDraft(strings.Split("to: a@example.com,\n  b@example.com\nSUBJECT:  hi \n"+
		"Attach: ~/My Files/a, b.pdf \n\t/tmp/c.png\n\nbody\n\nend", "\n"))
	if err != nil {
		t.Fatal(err)
	}
	want := draftEdit{
		To:      []string{"a@example.com", "b@example.com"},
		Subject: "hi",
		Attach:  []string{"~/My Files/a, b.pdf", "/tmp/c.png"},
		Body:    "body\n\nend",
	}
	if !reflect.DeepEqual(edit, want) {
		t.Errorf("got %+v, want %+v", edit, want)
	}

	for _, bad := range []string{
		"To: a@example.com\nbody without a separator",
		"Too: a@example.com\n\nbody",
		"To: a\nTo: b\n\nbody",
		" continued\n\nbody",
		"not a header\n\nbody",
	} {
		if _, err := parseDraft(strings.Split(bad, "\n")); err == nil {
			t.Errorf("parseDraft(%q): want an error", bad)
		}
	}
}
