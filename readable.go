package main

import (
	"regexp"

	"github.com/yoshphys/goda-himalaya.vim/mailmime"
)

// Readable is a message rendered for reading: goda_himalaya#read()'s raw RFC
// 5322 bytes parsed down to what a person cares about. Headers are
// RFC 2047-decoded; the body is decoded from its own
// Content-Transfer-Encoding and charset (prefers text/plain, falls back
// to a stripped text/html); Attachments is just filenames, never
// content. MIME structure itself (boundaries, Content-Type, etc.) is not
// shown.
type Readable struct {
	From        string   `json:"from"`
	To          string   `json:"to"`
	Cc          string   `json:"cc"`
	Subject     string   `json:"subject"`
	Date        string   `json:"date"`
	Body        string   `json:"body"`
	Attachments []string `json:"attachments"`
}

func readable(raw string) (Readable, error) {
	m, err := mailmime.Parse(raw)
	if err != nil {
		return Readable{}, err
	}
	return Readable{
		From:        m.From,
		To:          m.To,
		Cc:          m.Cc,
		Subject:     m.Subject,
		Date:        m.Date,
		Body:        m.Body,
		Attachments: m.Attachments,
	}, nil
}

// readableHTML is raw's own text/html part, with its own charset
// normalized to UTF-8 ("" when it has none) -- the html RPC handler's
// own helper, kept beside readable() since both start from the same
// mailmime.Parse().
func readableHTML(raw string) (string, error) {
	m, err := mailmime.Parse(raw)
	if err != nil {
		return "", err
	}
	if m.HTML == "" {
		return "", nil
	}
	return normalizeHTMLCharset(m.HTML), nil
}

var (
	metaCharsetRe          = regexp.MustCompile(`(?is)<meta\s+charset\s*=\s*["']?[^"'>]*["']?\s*/?>`)
	metaHTTPEquivCharsetRe = regexp.MustCompile(`(?is)<meta\s+http-equiv\s*=\s*["']?content-type["']?\s+content\s*=\s*["'][^"']*;\s*charset=[^"']*["']\s*/?>`)
	headOpenTagRe          = regexp.MustCompile(`(?i)<head[^>]*>`)
)

// normalizeHTMLCharset strips whatever charset html's own markup
// declares (a <meta charset=...> or <meta http-equiv="Content-Type"
// content="...; charset=...">) and inserts a fresh <meta
// charset="utf-8"> right after <head> (or at the very front, if html
// has no <head> of its own, as a MIME part's own body fragment often
// doesn't). html is already decoded to UTF-8 by the time this runs
// (mailmime.Parse() always decodes to UTF-8), but its own markup can
// still name the message's original charset (e.g. iso-2022-jp,
// Shift_JIS) if the source declared one -- left alone, a browser
// opening the saved file would decode these now-UTF-8 bytes under
// that stale declaration instead, garbling non-ASCII text.
func normalizeHTMLCharset(html string) string {
	html = metaCharsetRe.ReplaceAllString(html, "")
	html = metaHTTPEquivCharsetRe.ReplaceAllString(html, "")
	if loc := headOpenTagRe.FindStringIndex(html); loc != nil {
		return html[:loc[1]] + `<meta charset="utf-8">` + html[loc[1]:]
	}
	return `<meta charset="utf-8">` + html
}
