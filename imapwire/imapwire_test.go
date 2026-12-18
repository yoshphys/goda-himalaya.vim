package imapwire

import (
	"strings"
	"testing"
)

func crlf(s string) string { return strings.ReplaceAll(s, "\n", "\r\n") }

func TestParseFetchBodies(t *testing.T) {
	resp := crlf(`* OK [UIDVALIDITY 7] UIDs valid
a1 OK [READ-ONLY] Examine completed
* 12 FETCH (UID 1001 BODY[HEADER] {18}
Subject: hello

 BODY[1.MIME] {28}
Content-Type: text/plain

 BODY[1]<0> {5}
abcde)
* 13 FETCH (BODY[1] NIL BODYSTRUCTURE ("text" "plain" ("name" {3}
x)y) NIL) BODY[2] "q\"uoted" UID 1002)
* 14 FETCH (FLAGS (\Seen))
f1 OK Fetch completed
f2 NO [NONEXISTENT] gone
`)
	fetched, done, err := Parse([]byte(resp))
	if err != nil {
		t.Fatal(err)
	}
	m := fetched[1001]
	if string(m["HEADER"]) != "Subject: hello\r\n\r\n" {
		t.Errorf("HEADER %q", m["HEADER"])
	}
	if string(m["1.MIME"]) != "Content-Type: text/plain\r\n\r\n" {
		t.Errorf("1.MIME %q", m["1.MIME"])
	}
	if string(m["1"]) != "abcde" {
		t.Errorf("1 (partial) %q", m["1"])
	}
	m = fetched[1002]
	if v, ok := m["1"]; !ok || v != nil {
		t.Errorf("NIL section: %q present %v", v, ok)
	}
	if string(m["2"]) != `q"uoted` {
		t.Errorf("quoted section %q", m["2"])
	}
	if len(fetched) != 2 {
		t.Errorf("a FETCH with no UID was kept: %v", fetched)
	}
	if done["f1"].Status != "OK" || done["f2"].Status != "NO" || done["a1"].Status != "OK" {
		t.Errorf("completions %+v", done)
	}
}

func TestParseRejectsCutShortLiteral(t *testing.T) {
	if _, _, err := Parse([]byte("* 1 FETCH (UID 5 BODY[1] {10}\r\nabc")); err == nil {
		t.Error("want an error for a literal cut short")
	}
}

func TestEncodeMailbox(t *testing.T) {
	for in, want := range map[string]string{
		"INBOX":              "INBOX",
		"Sent Messages":      "Sent Messages",
		"A&B":                "A&-B",
		"~peter/mail/台北/日本語": "~peter/mail/&U,BTFw-/&ZeVnLIqe-",
	} {
		if got := EncodeMailbox(in); got != want {
			t.Errorf("EncodeMailbox(%q) = %q, want %q", in, got, want)
		}
	}
	if got := QuoteMailbox(`a"b\c`); got != `"a\"b\\c"` {
		t.Errorf("QuoteMailbox = %s", got)
	}
}
