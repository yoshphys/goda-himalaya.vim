// Package mailmime parses a raw RFC 5322 message (as `himalaya message
// read --raw` gives it) into its user-facing parts: headers decoded from
// RFC 2047 encoded-words, a body decoded from its own
// Content-Transfer-Encoding and charset, and attachment filenames. It
// knows nothing about himalaya or goda.vim; the caller feeds it raw bytes.
package mailmime

import (
	"bufio"
	"encoding/base64"
	"html"
	"io"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net/mail"
	"regexp"
	"strings"
	"time"

	"golang.org/x/text/encoding/htmlindex"
)

// Message is a parsed message: headers decoded from RFC 2047
// encoded-words (not split into {name, email} pairs: himalayacli.Envelope
// already does that from the CLI's own JSON; this package only ever sees
// raw bytes), a best-effort plain-text body, the message's own text/html
// part verbatim (HTML, "" when it has none -- kept alongside Body, not
// instead of it, since a multipart/alternative message with both parts
// still wants Body to prefer the plain-text one), and attachment
// filenames (not their content).
type Message struct {
	From, To, Cc, Subject, Date string
	// MessageID is the Message-ID header, angle brackets and all.
	MessageID   string
	Body        string
	HTML        string
	Attachments []string
}

// Parse parses raw. The body is the first text/plain part found walking
// multipart/* parts depth-first, decoded to UTF-8, or a
// crude HTML-tag-stripped text/html part when no text/plain part exists.
// A part with a filename (Content-Disposition or Content-Type "name") is
// treated as an attachment and excluded from the body search.
func Parse(raw string) (Message, error) {
	msg, err := mail.ReadMessage(strings.NewReader(raw))
	if err != nil {
		return Message{}, err
	}
	m := headerFields(msg.Header)

	mediaType, params, err := mime.ParseMediaType(msg.Header.Get("Content-Type"))
	if err != nil {
		// No or invalid Content-Type: treat the whole body as plain text.
		body, err := decodeBody(msg.Body, msg.Header.Get("Content-Transfer-Encoding"), "")
		if err != nil {
			return Message{}, err
		}
		m.Body = body
		return m, nil
	}
	if !strings.HasPrefix(mediaType, "multipart/") {
		body, err := decodeBody(msg.Body, msg.Header.Get("Content-Transfer-Encoding"), params["charset"])
		if err != nil {
			return Message{}, err
		}
		if mediaType == "text/html" {
			m.HTML = body
			body = stripHTML(body)
		}
		m.Body = body
		return m, nil
	}
	plain, html, attachments, err := walkMultipart(msg.Body, params["boundary"])
	if err != nil {
		return Message{}, err
	}
	m.Attachments = attachments
	m.HTML = html
	if plain != "" {
		m.Body = plain
	} else {
		m.Body = stripHTML(html)
	}
	return m, nil
}

// headerDecoder decodes RFC 2047 encoded-words. mime.WordDecoder only
// understands us-ascii/iso-8859-1/utf-8 out of the box; CharsetReader
// lets it decode any encoded-word charset (e.g. ISO-2022-JP, common in
// Japanese mail) the same way decodeBody does.
var headerDecoder = &mime.WordDecoder{
	CharsetReader: func(charset string, input io.Reader) (io.Reader, error) {
		enc, err := htmlindex.Get(charset)
		if err != nil {
			return input, nil
		}
		return enc.NewDecoder().Reader(input), nil
	},
}

// headerFields is a Message with only the fields read from h.
func headerFields(h mail.Header) Message {
	header := func(key string) string {
		v := h.Get(key)
		if d, err := headerDecoder.DecodeHeader(v); err == nil {
			return d
		}
		return v
	}
	m := Message{
		From:      header("From"),
		To:        header("To"),
		Cc:        header("Cc"),
		Subject:   header("Subject"),
		Date:      h.Get("Date"),
		MessageID: strings.TrimSpace(h.Get("Message-ID")),
	}
	if m.Date == "" {
		m.Date = fallbackDateFromReceived(h.Get("Received"))
	}
	return m
}

// ParseHeader parses a message's header block alone (as IMAP's
// BODY[HEADER] gives it): a Message with every field but the body ones.
func ParseHeader(raw string) (Message, error) {
	if !strings.HasSuffix(raw, "\n\n") && !strings.HasSuffix(raw, "\r\n\r\n") {
		raw += "\r\n"
	}
	msg, err := mail.ReadMessage(strings.NewReader(raw))
	if err != nil {
		return Message{}, err
	}
	return headerFields(msg.Header), nil
}

// DecodePart decodes one text part of a message, fetched on its own
// (as IMAP's BODY[n] gives it), using {mimeHeader}: the part's own MIME
// header (BODY[n.MIME]), or the message's header for a message that is
// a single part. Returns its text, and whether it is HTML (as is, not
// stripped). A body cut short (a partial fetch) decodes as far as it
// goes rather than failing.
func DecodePart(mimeHeader string, body []byte) (string, bool) {
	var contentType, encoding string
	if !strings.HasSuffix(mimeHeader, "\n\n") && !strings.HasSuffix(mimeHeader, "\r\n\r\n") {
		mimeHeader += "\r\n"
	}
	if msg, err := mail.ReadMessage(strings.NewReader(mimeHeader)); err == nil {
		contentType = msg.Header.Get("Content-Type")
		encoding = msg.Header.Get("Content-Transfer-Encoding")
	}
	mediaType, params, err := mime.ParseMediaType(contentType)
	if err != nil {
		mediaType, params = "text/plain", nil
	}
	text, _ := decodeBody(strings.NewReader(string(body)), encoding, params["charset"])
	return text, mediaType == "text/html"
}

// TextFromParts is the text a full-text index should hold for a message
// whose text/plain parts' text is {plain} and text/html parts' is
// {html} (as is): Message.SearchText, for parts fetched one by one
// rather than parsed out of the whole message.
func TextFromParts(plain, html string) string {
	if plain == "" {
		return stripHTML(html)
	}
	return Message{Body: plain, HTML: html}.SearchText()
}

// shortPlainBody is how short (in characters, spaces aside) a text/plain
// body may be before SearchText adds the HTML part's text to it.
const shortPlainBody = 200

// SearchText is the text a full-text index should hold for m: its Body,
// plus its HTML part's text when Body is so short that it is likely only
// a stub ("view this message in your browser") for an HTML-first message
// whose real content is the HTML.
func (m Message) SearchText() string {
	if m.HTML == "" || m.Body == "" {
		return m.Body
	}
	n := 0
	for _, r := range m.Body {
		if r != ' ' && r != '\n' && r != '\r' && r != '\t' {
			n++
		}
	}
	if n >= shortPlainBody {
		return m.Body
	}
	return m.Body + "\n" + stripHTML(m.HTML)
}

// FallbackDate recovers a rough received-at time, in the same RFC 3339
// shape a Date header's value would normally give, from the topmost
// Received header of a message whose own Date header is missing (some
// mail is sent with no Date header at all, by broken or script-driven
// clients). "" if even that cannot be found.
func FallbackDate(raw string) string {
	msg, err := mail.ReadMessage(strings.NewReader(raw))
	if err != nil {
		return ""
	}
	return fallbackDateFromReceived(msg.Header.Get("Received"))
}

// receivedDateCommentRe strips a Received header's trailing timezone-name
// comment (e.g. "(JST)"), which some net/mail versions do not themselves
// tolerate in the date part.
var receivedDateCommentRe = regexp.MustCompile(`\s*\([^)]*\)\s*$`)

func fallbackDateFromReceived(received string) string {
	if received == "" {
		return ""
	}
	// A Received header is "by ...; <date>": the date is whatever
	// follows the last semicolon.
	i := strings.LastIndex(received, ";")
	if i < 0 {
		return ""
	}
	datePart := receivedDateCommentRe.ReplaceAllString(received[i+1:], "")
	t, err := mail.ParseDate(strings.TrimSpace(datePart))
	if err != nil {
		return ""
	}
	return t.Format(time.RFC3339)
}

func walkMultipart(r io.Reader, boundary string) (plain, html string, attachments []string, err error) {
	mr := multipart.NewReader(r, boundary)
	for {
		part, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			return plain, html, attachments, err
		}
		mediaType, params, _ := mime.ParseMediaType(part.Header.Get("Content-Type"))
		if strings.HasPrefix(mediaType, "multipart/") {
			p, h, a, err := walkMultipart(part, params["boundary"])
			if err != nil {
				return plain, html, attachments, err
			}
			if plain == "" {
				plain = p
			}
			if html == "" {
				html = h
			}
			attachments = append(attachments, a...)
			continue
		}
		// part.FileName() already undoes RFC 2231/2047 encoding of the
		// filename itself, from either Content-Disposition or Content-Type.
		if name := part.FileName(); name != "" {
			attachments = append(attachments, name)
			continue
		}
		// mime/multipart already undoes a part's quoted-printable encoding
		// itself (and drops the header), so this only ever sees base64 or
		// an identity encoding.
		body, err := decodeBody(part, part.Header.Get("Content-Transfer-Encoding"), params["charset"])
		if err != nil {
			continue
		}
		switch mediaType {
		case "text/plain":
			if plain == "" {
				plain = body
			}
		case "text/html":
			if html == "" {
				html = body
			}
		}
	}
	return plain, html, attachments, nil
}

// decodeBody undoes encoding (a Content-Transfer-Encoding) and then
// charset (a Content-Type charset parameter, "" or unknown meaning it is
// taken as UTF-8 already).
func decodeBody(r io.Reader, encoding, charset string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "quoted-printable":
		r = quotedprintable.NewReader(r)
	case "base64":
		r = base64.NewDecoder(base64.StdEncoding, bufio.NewReader(r))
	}
	if charset != "" {
		if enc, err := htmlindex.Get(charset); err == nil {
			r = enc.NewDecoder().Reader(r)
		}
	}
	// What was decoded before an error is returned with it: a caller
	// with a body cut short on purpose (DecodePart) keeps it.
	b, err := io.ReadAll(r)
	return string(b), err
}

var (
	htmlInvisibleRe = regexp.MustCompile(`(?is)<(style|script|head)\b.*?</(style|script|head)\s*>`)
	htmlTagRe       = regexp.MustCompile(`<[^>]*>`)
)

// stripHTML is a crude HTML-to-text: <style>/<script>/<head> blocks
// dropped whole, every other tag dropped, entities unescaped, whitespace
// collapsed. Good enough to index or read, not to render faithfully.
func stripHTML(s string) string {
	s = htmlInvisibleRe.ReplaceAllString(s, " ")
	s = htmlTagRe.ReplaceAllString(s, " ")
	return strings.Join(strings.Fields(html.UnescapeString(s)), " ")
}
