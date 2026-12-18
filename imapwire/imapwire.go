// Package imapwire reads the little of the IMAP protocol this plugin
// speaks itself through `himalaya imap raw`: the BODY[...] items of FETCH
// responses, and a mailbox name quoted for a command. It knows nothing
// about himalaya; the caller hands it the server's verbatim response.
package imapwire

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf16"
)

// Fetched is every message's BODY[...] items in a response, by UID, then
// by section ("HEADER", "1", "1.2.MIME", ...; a partial fetch's origin
// "<0>" dropped). A section the server answered NIL for is present, nil.
type Fetched map[uint64]map[string][]byte

// Completion is a tagged command's final status: "OK", "NO" or "BAD",
// and the rest of its line.
type Completion struct {
	Status string
	Text   string
}

// Parse reads a server response: the FETCH responses' BODY items (other
// items, and every other untagged response, are skipped) and each tagged
// command's completion. A FETCH response without a UID item is skipped:
// only UID FETCH is meant to be read with this.
func Parse(b []byte) (Fetched, map[string]Completion, error) {
	p := &parser{b: b}
	fetched := Fetched{}
	done := map[string]Completion{}
	for p.pos < len(p.b) {
		if p.b[p.pos] == '*' {
			if err := p.untagged(fetched); err != nil {
				return nil, nil, err
			}
			continue
		}
		if p.b[p.pos] == '+' {
			p.skipLine()
			continue
		}
		line := p.line()
		tag, rest, _ := strings.Cut(line, " ")
		status, text, _ := strings.Cut(rest, " ")
		if tag != "" {
			done[tag] = Completion{Status: strings.ToUpper(status), Text: text}
		}
	}
	return fetched, done, nil
}

type parser struct {
	b   []byte
	pos int
}

func (p *parser) errorf(format string, args ...any) error {
	return fmt.Errorf("imapwire: at byte %d: %s", p.pos, fmt.Sprintf(format, args...))
}

// line returns the rest of the current line, without its CRLF, and moves
// past it.
func (p *parser) line() string {
	i := bytes.IndexByte(p.b[p.pos:], '\n')
	if i < 0 {
		s := string(p.b[p.pos:])
		p.pos = len(p.b)
		return strings.TrimRight(s, "\r")
	}
	s := string(p.b[p.pos : p.pos+i])
	p.pos += i + 1
	return strings.TrimRight(s, "\r")
}

func (p *parser) skipLine() { p.line() }

func (p *parser) skipSpaces() {
	for p.pos < len(p.b) && p.b[p.pos] == ' ' {
		p.pos++
	}
}

// untagged reads one "* ..." response.
func (p *parser) untagged(fetched Fetched) error {
	start := p.pos
	p.pos++ // '*'
	p.skipSpaces()
	numStart := p.pos
	for p.pos < len(p.b) && p.b[p.pos] >= '0' && p.b[p.pos] <= '9' {
		p.pos++
	}
	if p.pos == numStart || !bytes.HasPrefix(p.b[p.pos:], []byte(" FETCH (")) {
		p.pos = start
		p.skipLine()
		return nil
	}
	p.pos += len(" FETCH (")
	var uid uint64
	items := map[string][]byte{}
	for {
		p.skipSpaces()
		if p.pos >= len(p.b) {
			return p.errorf("FETCH response cut short")
		}
		if p.b[p.pos] == ')' {
			p.pos++
			p.skipLine()
			break
		}
		name, err := p.itemName()
		if err != nil {
			return err
		}
		p.skipSpaces()
		v, isNil, err := p.value()
		if err != nil {
			return err
		}
		upper := strings.ToUpper(name)
		switch {
		case upper == "UID":
			n, err := strconv.ParseUint(string(v), 10, 64)
			if err != nil {
				return p.errorf("UID %q: %v", v, err)
			}
			uid = n
		case strings.HasPrefix(upper, "BODY["):
			section := name[len("BODY["):strings.LastIndexByte(name, ']')]
			if isNil {
				items[strings.ToUpper(section)] = nil
			} else {
				items[strings.ToUpper(section)] = v
			}
		}
	}
	if uid == 0 {
		return nil
	}
	if fetched[uid] == nil {
		fetched[uid] = map[string][]byte{}
	}
	for k, v := range items {
		fetched[uid][k] = v
	}
	return nil
}

// itemName reads a FETCH item's name: an atom, with a bracketed section
// (which may hold spaces and parentheses) and a partial origin "<n>".
func (p *parser) itemName() (string, error) {
	start := p.pos
	for p.pos < len(p.b) {
		c := p.b[p.pos]
		switch {
		case c == '[':
			end := bytes.IndexByte(p.b[p.pos:], ']')
			if end < 0 {
				return "", p.errorf("unclosed section")
			}
			p.pos += end + 1
			if p.pos < len(p.b) && p.b[p.pos] == '<' {
				end := bytes.IndexByte(p.b[p.pos:], '>')
				if end < 0 {
					return "", p.errorf("unclosed origin")
				}
				p.pos += end + 1
			}
			return string(p.b[start:p.pos]), nil
		case c == ' ' || c == '(' || c == ')' || c == '\r' || c == '\n':
			if p.pos == start {
				return "", p.errorf("empty item name")
			}
			return string(p.b[start:p.pos]), nil
		}
		p.pos++
	}
	return "", p.errorf("item name cut short")
}

// value reads one value: an atom or number, NIL, a quoted string, a
// literal ({n} or ~{n}, then n bytes), or a parenthesized list (returned
// as its raw bytes).
func (p *parser) value() ([]byte, bool, error) {
	if p.pos >= len(p.b) {
		return nil, false, p.errorf("value cut short")
	}
	switch c := p.b[p.pos]; {
	case c == '"':
		return p.quoted()
	case c == '{' || (c == '~' && p.pos+1 < len(p.b) && p.b[p.pos+1] == '{'):
		return p.literal()
	case c == '(':
		start := p.pos
		if err := p.skipList(); err != nil {
			return nil, false, err
		}
		return p.b[start:p.pos], false, nil
	default:
		start := p.pos
		for p.pos < len(p.b) {
			c := p.b[p.pos]
			if c == ' ' || c == ')' || c == '\r' || c == '\n' {
				break
			}
			p.pos++
		}
		v := p.b[start:p.pos]
		return v, strings.EqualFold(string(v), "NIL"), nil
	}
}

func (p *parser) quoted() ([]byte, bool, error) {
	p.pos++ // opening quote
	var out []byte
	for p.pos < len(p.b) {
		c := p.b[p.pos]
		switch c {
		case '\\':
			if p.pos+1 >= len(p.b) {
				return nil, false, p.errorf("quoted string cut short")
			}
			out = append(out, p.b[p.pos+1])
			p.pos += 2
		case '"':
			p.pos++
			return out, false, nil
		default:
			out = append(out, c)
			p.pos++
		}
	}
	return nil, false, p.errorf("unclosed quoted string")
}

func (p *parser) literal() ([]byte, bool, error) {
	if p.b[p.pos] == '~' {
		p.pos++
	}
	end := bytes.IndexByte(p.b[p.pos:], '}')
	if end < 0 {
		return nil, false, p.errorf("unclosed literal length")
	}
	n, err := strconv.Atoi(strings.TrimSuffix(string(p.b[p.pos+1:p.pos+end]), "+"))
	if err != nil || n < 0 {
		return nil, false, p.errorf("literal length %q", p.b[p.pos+1:p.pos+end])
	}
	p.pos += end + 1
	if bytes.HasPrefix(p.b[p.pos:], []byte("\r\n")) {
		p.pos += 2
	} else if p.pos < len(p.b) && p.b[p.pos] == '\n' {
		p.pos++
	}
	if p.pos+n > len(p.b) {
		return nil, false, p.errorf("literal of %d bytes cut short", n)
	}
	v := p.b[p.pos : p.pos+n]
	p.pos += n
	return v, false, nil
}

// skipList moves past a parenthesized list, nested lists, quoted strings
// and literals inside it included.
func (p *parser) skipList() error {
	depth := 0
	for p.pos < len(p.b) {
		switch c := p.b[p.pos]; {
		case c == '(':
			depth++
			p.pos++
		case c == ')':
			depth--
			p.pos++
			if depth == 0 {
				return nil
			}
		case c == '"':
			if _, _, err := p.quoted(); err != nil {
				return err
			}
		case c == '{' || (c == '~' && p.pos+1 < len(p.b) && p.b[p.pos+1] == '{'):
			if _, _, err := p.literal(); err != nil {
				return err
			}
		default:
			p.pos++
		}
	}
	return p.errorf("unclosed list")
}

// QuoteMailbox is mailbox as an IMAP astring for a command: in modified
// UTF-7 (RFC 3501 5.1.3), as IMAP spells any name not plain ASCII, and
// quoted.
func QuoteMailbox(mailbox string) string {
	enc := EncodeMailbox(mailbox)
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(enc) + `"`
}

// EncodeMailbox is mailbox in IMAP's modified UTF-7: printable ASCII as
// is ("&" as "&-"), and every run of anything else as UTF-16 in
// modified base64 between "&" and "-".
func EncodeMailbox(mailbox string) string {
	var b strings.Builder
	var run []rune
	flush := func() {
		if len(run) == 0 {
			return
		}
		u := utf16.Encode(run)
		raw := make([]byte, 0, len(u)*2)
		for _, c := range u {
			raw = append(raw, byte(c>>8), byte(c))
		}
		s := base64.RawStdEncoding.EncodeToString(raw)
		b.WriteByte('&')
		b.WriteString(strings.ReplaceAll(s, "/", ","))
		b.WriteByte('-')
		run = run[:0]
	}
	for _, r := range mailbox {
		if r >= 0x20 && r <= 0x7e {
			flush()
			if r == '&' {
				b.WriteString("&-")
			} else {
				b.WriteRune(r)
			}
			continue
		}
		run = append(run, r)
	}
	flush()
	return b.String()
}
