package imapwire

import (
	"fmt"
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

// fffd is U+FFFD, as `himalaya imap raw` prints a byte that is not valid
// UTF-8 in place of it.
const fffd = "�"

// A literal printed with bytes replaced by U+FFFD is longer than the
// server said: it is read to where the response goes on, not cut short at
// the declared length, which would leave the parser inside the body.
func TestParseLiteralWithReplacedBytes(t *testing.T) {
	// "caf\xe9 o k" (8 bytes) printed with \xe9 as U+FFFD (10 bytes); the
	// declared end, 2 bytes early, lands on the space inside it.
	body := "caf" + fffd + " o k"
	resp := crlf("* 1 FETCH (UID 7 BODY[1] {8}\n"+body+" BODY[HEADER] {9}\nSubject: )\n") +
		// \xe3\x81 (2 bytes: a cut-short sequence) printed as one U+FFFD;
		// the body ends in spaces, as text often does.
		crlf("* 2 FETCH (UID 8 BODY[1] {6}\n"+"a"+fffd+"b  "+")\n") +
		// "\xe9\xe9\xe9 a b" (7 bytes), each \xe9 printed as U+FFFD: the
		// spaces past the declared end are inside the body, not after it.
		crlf("* 3 FETCH (UID 9 BODY[1] {7}\n"+fffd+fffd+fffd+" a b"+")\n") +
		crlf("x1 OK done\n")
	fetched, done, err := Parse([]byte(resp))
	if err != nil {
		t.Fatal(err)
	}
	if got := string(fetched[7]["1"]); got != body {
		t.Errorf("uid 7 body %q, want %q", got, body)
	}
	if got := string(fetched[7]["HEADER"]); got != "Subject: " {
		t.Errorf("uid 7 header %q", got)
	}
	if got := string(fetched[8]["1"]); got != "a"+fffd+"b  " {
		t.Errorf("uid 8 body %q", got)
	}
	if got := string(fetched[9]["1"]); got != fffd+fffd+fffd+" a b" {
		t.Errorf("uid 9 body %q", got)
	}
	if done["x1"].Status != "OK" {
		t.Errorf("completions %+v", done)
	}
}

// A U+FFFD the message really holds (valid UTF-8, its 3 bytes counted)
// leaves the declared length right, and it is kept.
func TestParseLiteralWithRealReplacementChar(t *testing.T) {
	body := "x" + fffd + "y"
	resp := crlf("* 1 FETCH (UID 7 BODY[1] {5}\n" + body + " UID 7)\nx1 OK done\n")
	fetched, _, err := Parse([]byte(resp))
	if err != nil {
		t.Fatal(err)
	}
	if got := string(fetched[7]["1"]); got != body {
		t.Errorf("body %q, want %q", got, body)
	}
}

// What plainly goes on after a value: the next item, or the line's end
// followed by nothing, another response or a completion, as servers
// write them -- and nothing else, least of all what a message may say.
func TestGoesOn(t *testing.T) {
	for rest, want := range map[string]bool{
		" BODY[1] {3}":                true,
		" BODY[HEADER] NIL":           true,
		" BODY (\"TEXT\" \"PLAIN\"":   true,
		" UID 7)":                     true,
		" FLAGS (\\Seen))":            true,
		" FLAGS ())":                  true,
		" MODSEQ (5))":                true,
		" RFC822.SIZE 10":             true,
		" INTERNALDATE \"17-Jul-1996": true,
		" RFC822.TEXT {5}":            true,
		" X-GM-MSGID 5":               true,
		")\r\n":                       true,
		")\r\n\r\n":                   true,
		")\r\n* 2 FETCH (":            true,
		")\r\n* 12 EXISTS\r\n":        true,
		")\r\n* OK still here\r\n":    true,
		")\r\n* BYE\r\n":              true,
		")\r\nx1 OK done\r\n":         true,
		")\r\nx1 NO such\r\n":         true,
		")\r\nx1 BAD\r\n":             true,
		")\r\nA001 OK\r\n":            true,
		"":                            false,
		" o k":                        false,
		" X-OTHER 5":                  false,
		"BODY[1]":                     false,
		")":                           false,
		") UID 7":                     false,
		// What text says, CSS and prose alike.
		" body { margin: 0 }":    false,
		" BODY { margin: 0 }":    false,
		" body[1]":               false,
		" uid 7":                 false,
		" UID is 7":              false,
		" flags (":               false,
		" FLAGS raised":          false,
		" ENVELOPE please":       false,
		" RFC822 says":           false,
		" RFC822.SIZE is":        false,
		")\r\n* one\r\n":         false,
		")\r\n*bold*":            false,
		")\r\n* 2 fetch (":       false,
		")\r\n* 2 things\r\n":    false,
		")\r\n* FETCH (":         false,
		")\r\n* 2\r\n":           false,
		")\r\nthat's ok then":    false,
		")\r\nThat's OK then":    false,
		")\r\nx1 ok done\r\n":    false,
		")\r\nIt OK then\r\n":    false,
		")\r\nx1  OK\r\n":        false,
		")\r\nx1\r\n":            false,
		")\r\nx1 OKAY\r\n":       false,
		")\r\nnext line of it":   false,
		")\r\nmore\r\nx1 OK\r\n": false,
	} {
		p := &parser{b: []byte("xx" + rest)}
		if got := p.goesOn(2); got != want {
			t.Errorf("goesOn(%q) = %v, want %v", rest, got, want)
		}
	}
}

// Text of a message that only resembles the response going on does not
// end a literal printed with replaced bytes early: the body is read
// whole, and the message after it is found.
func TestParseLiteralWithReplacedBytesAndLookalikeText(t *testing.T) {
	// Ten bytes each printed as U+FFFD: every end from 20 bytes before
	// the real one on agrees with the declared length.
	lead := strings.Repeat(fffd, 10)
	for name, tail := range map[string]string{
		"CSS":        " p { } body { margin: 0 }",
		"bullets":    " (see)\r\n* one\r\n* two",
		"ok line":    " (see)\r\nthat's ok then",
		"OK line":    " (see)\r\nThat's OK then",
		"item words": " the UID is 7 and FLAGS raised",
	} {
		body := lead + tail
		resp := fmt.Sprintf("* 1 FETCH (UID 7 BODY[1] {%d}\r\n%s)\r\n", 10+len(tail), body) +
			"* 2 FETCH (UID 8 BODY[1] {2}\r\nhi)\r\nx1 OK done\r\n"
		fetched, done, err := Parse([]byte(resp))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if got := string(fetched[7]["1"]); got != body {
			t.Errorf("%s: uid 7 body %q, want %q", name, got, body)
		}
		if got := string(fetched[8]["1"]); got != "hi" {
			t.Errorf("%s: uid 8 body %q", name, got)
		}
		if len(done) != 1 || done["x1"].Status != "OK" {
			t.Errorf("%s: completions %+v", name, done)
		}
	}
}

// A literal inside a list keeps its declared length, a U+FFFD the
// message really holds in it or not: what follows it there is nothing
// goesOn knows, and an end sought further on would take the list's ")".
func TestParseLiteralInListKeepsDeclaredLength(t *testing.T) {
	resp := crlf("* 1 FETCH (UID 7 ENVELOPE (NIL {5}\nx" + fffd + "y) BODY[1] {2}\nhi)\n" +
		"* 2 FETCH (UID 8 BODY[1] {2}\nho ENVELOPE (NIL {5}\nx" + fffd + "y))\nx1 OK done\n")
	fetched, done, err := Parse([]byte(resp))
	if err != nil {
		t.Fatal(err)
	}
	if got := string(fetched[7]["1"]); got != "hi" {
		t.Errorf("uid 7 body %q", got)
	}
	if got := string(fetched[8]["1"]); got != "ho" {
		t.Errorf("uid 8 body %q", got)
	}
	if done["x1"].Status != "OK" {
		t.Errorf("completions %+v", done)
	}
}
