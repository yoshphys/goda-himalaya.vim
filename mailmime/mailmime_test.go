package mailmime

import (
	"strings"
	"testing"
)

func crlf(s string) string { return strings.ReplaceAll(s, "\n", "\r\n") }

func TestParseSinglePart(t *testing.T) {
	raw := crlf("Subject: x\nContent-Type: text/plain; charset=utf-8\nContent-Transfer-Encoding: quoted-printable\n\nh=C3=A9llo\n")
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(got.Body) != "héllo" {
		t.Errorf("got %q", got.Body)
	}
}

func TestParseISO2022JP(t *testing.T) {
	// "こんにちは" in ISO-2022-JP, base64-encoded.
	raw := crlf("Subject: x\nContent-Type: text/plain; charset=ISO-2022-JP\nContent-Transfer-Encoding: base64\n\nGyRCJDMkcyRLJEEkTxsoQg==\n")
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(got.Body) != "こんにちは" {
		t.Errorf("got %q", got.Body)
	}
}

func TestParseMultipartPrefersPlain(t *testing.T) {
	raw := crlf(`Subject: x
MIME-Version: 1.0
Content-Type: multipart/alternative; boundary=B

--B
Content-Type: text/html; charset=utf-8

<p>html</p>
--B
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: base64

cGxhaW4=
--B--
`)
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.Body != "plain" {
		t.Errorf("got %q", got.Body)
	}
	if strings.TrimSpace(got.HTML) != "<p>html</p>" {
		t.Errorf("HTML: got %q, want the verbatim part even though Body preferred plain", got.HTML)
	}
}

func TestParseHTMLOnly(t *testing.T) {
	raw := crlf("Subject: x\nContent-Type: text/html\n\n<html><head><style>p{color:red}</style></head><body><p>a &amp; b</p></body></html>\n")
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.Body != "a & b" {
		t.Errorf("got %q", got.Body)
	}
	if strings.TrimSpace(got.HTML) != "<html><head><style>p{color:red}</style></head><body><p>a &amp; b</p></body></html>" {
		t.Errorf("HTML: got %q, want the verbatim markup, not stripped", got.HTML)
	}
}

func TestParseNoHTMLPart(t *testing.T) {
	raw := crlf("Subject: x\nContent-Type: text/plain; charset=utf-8\n\nhello\n")
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.HTML != "" {
		t.Errorf("HTML: got %q, want empty for a plain-text-only message", got.HTML)
	}
}

func TestParseDecodesEncodedWordSubject(t *testing.T) {
	// "テスト" (ISO-2022-JP) RFC 2047-encoded.
	raw := crlf("Subject: =?ISO-2022-JP?B?GyRCJUYlOSVIGyhC?=\nContent-Type: text/plain; charset=utf-8\n\nbody\n")
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.Subject != "テスト" {
		t.Errorf("got %q", got.Subject)
	}
}

func TestParseAttachmentExcludedFromBody(t *testing.T) {
	raw := crlf(`Subject: x
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary=B

--B
Content-Type: text/plain; charset=utf-8

body text
--B
Content-Type: application/octet-stream
Content-Disposition: attachment; filename="note.txt"
Content-Transfer-Encoding: base64

Zm9v
--B--
`)
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got.Body != "body text" {
		t.Errorf("body: got %q", got.Body)
	}
	if len(got.Attachments) != 1 || got.Attachments[0] != "note.txt" {
		t.Errorf("attachments: got %v", got.Attachments)
	}
}

func TestParseFallsBackToReceivedWhenNoDateHeader(t *testing.T) {
	// A real-world case: a script-sent message with no Date header at
	// all (himalaya's own envelope list reports "date": null for it).
	raw := crlf(`From: watanabe@example.jp
To: neall@example.jp
Subject: Reminder
Received: from [100.87.247.42] (host.example.jp [126.207.161.16])
	by mail.example.jp (Postfix) with ESMTPSA id 02E8A20075
	for <neall@example.jp>; Mon, 23 Nov 2026 11:59:10 +0900 (JST)
Content-Type: text/plain; charset=utf-8

body
`)
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	want := "2026-11-23T11:59:10+09:00"
	if got.Date != want {
		t.Errorf("got %q, want %q", got.Date, want)
	}
}

func TestFallbackDateNoReceivedHeader(t *testing.T) {
	if got := FallbackDate(crlf("Subject: x\n\nbody\n")); got != "" {
		t.Errorf("got %q, want \"\"", got)
	}
}

func TestParseMessageID(t *testing.T) {
	m, err := Parse("Message-ID: <abc@example.com>\r\nSubject: x\r\n\r\nbody\r\n")
	if err != nil {
		t.Fatal(err)
	}
	if m.MessageID != "<abc@example.com>" {
		t.Errorf("got %q", m.MessageID)
	}
}

func TestSearchTextAddsHTMLToAStubPlainBody(t *testing.T) {
	stub := Message{Body: "View this email in your browser", HTML: "<p>Seminar on <b>lattice QCD</b></p>"}
	if got := stub.SearchText(); !strings.Contains(got, "lattice QCD") || !strings.Contains(got, "View this email") {
		t.Errorf("stub: got %q", got)
	}
	long := Message{Body: strings.Repeat("plain text ", 40), HTML: "<p>only in html</p>"}
	if got := long.SearchText(); strings.Contains(got, "only in html") {
		t.Errorf("a real plain body should be enough on its own: got %q", got)
	}
	plainOnly := Message{Body: "short"}
	if got := plainOnly.SearchText(); got != "short" {
		t.Errorf("got %q", got)
	}
}

func TestParseHeaderAndDecodePart(t *testing.T) {
	h, err := ParseHeader("From: =?ISO-2022-JP?B?GyRCOzNFRBsoQg==?= <y@example.com>\r\nSubject: hi\r\nMessage-ID: <m@x>\r\n\r\n")
	if err != nil {
		t.Fatal(err)
	}
	if h.From != "山田 <y@example.com>" || h.Subject != "hi" || h.MessageID != "<m@x>" {
		t.Errorf("header %+v", h)
	}
	text, isHTML := DecodePart("Content-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n",
		[]byte("PHA+5Lya6K2wPC9wPg=="))
	if text != "<p>会議</p>" || !isHTML {
		t.Errorf("decoded %q html %v", text, isHTML)
	}
	// Cut short mid-base64, as a partial fetch leaves it: what decodes,
	// decodes.
	// 5Lya6K2w5Lya is 会議会: drop its last 2 characters, mid-quantum.
	text, _ = DecodePart("Content-Transfer-Encoding: base64\r\n\r\n", []byte("5Lya6K2w5L"))
	if !strings.HasPrefix(text, "会議") {
		t.Errorf("partial %q", text)
	}
	if got := TextFromParts("", "<p>only <b>html</b></p>"); got != "only html" {
		t.Errorf("TextFromParts html-only %q", got)
	}
}
