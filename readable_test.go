package main

import (
	"strings"
	"testing"
)

func crlf(s string) string { return strings.ReplaceAll(s, "\n", "\r\n") }

func TestReadableHTMLReturnsItsOwnPart(t *testing.T) {
	raw := crlf("Subject: x\nContent-Type: text/html\n\n<p>hi</p>\n")
	got, err := readableHTML(raw)
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(got) != `<meta charset="utf-8"><p>hi</p>` {
		t.Errorf("got %q", got)
	}
}

func TestReadableHTMLEmptyForPlainTextOnly(t *testing.T) {
	raw := crlf("Subject: x\nContent-Type: text/plain; charset=utf-8\n\nhello\n")
	got, err := readableHTML(raw)
	if err != nil {
		t.Fatal(err)
	}
	if got != "" {
		t.Errorf("got %q, want empty", got)
	}
}

func TestNormalizeHTMLCharsetStripsMetaCharsetAndInsertsUTF8AfterHead(t *testing.T) {
	got := normalizeHTMLCharset(`<html><head><meta charset="iso-2022-jp"><title>x</title></head><body>hi</body></html>`)
	if strings.Contains(got, "iso-2022-jp") {
		t.Errorf("stale charset not removed: %q", got)
	}
	want := `<html><head><meta charset="utf-8"><title>x</title></head><body>hi</body></html>`
	if got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

func TestNormalizeHTMLCharsetStripsHTTPEquivVariant(t *testing.T) {
	got := normalizeHTMLCharset(`<head><meta http-equiv="Content-Type" content="text/html; charset=Shift_JIS"></head>`)
	if strings.Contains(got, "Shift_JIS") {
		t.Errorf("stale charset not removed: %q", got)
	}
	if !strings.Contains(got, `<meta charset="utf-8">`) {
		t.Errorf("fresh UTF-8 meta not inserted: %q", got)
	}
}

func TestNormalizeHTMLCharsetPrependsWhenNoHeadTag(t *testing.T) {
	got := normalizeHTMLCharset(`<p>hi</p>`)
	want := `<meta charset="utf-8"><p>hi</p>`
	if got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

func TestReadableHTMLNormalizesCharsetOfARealMessage(t *testing.T) {
	raw := crlf(`Subject: x
Content-Type: text/html; charset=utf-8

<html><head><meta charset="iso-2022-jp"></head><body>hi</body></html>
`)
	got, err := readableHTML(raw)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(got, "iso-2022-jp") {
		t.Errorf("readableHTML did not normalize the charset: %q", got)
	}
	if !strings.Contains(got, `<meta charset="utf-8">`) {
		t.Errorf("readableHTML did not insert a UTF-8 meta: %q", got)
	}
}
