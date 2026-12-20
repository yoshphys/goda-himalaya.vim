// Package imapwire reads the little of the IMAP protocol this plugin
// speaks itself through `himalaya imap raw`: the BODY[...] items of FETCH
// responses, and a mailbox name quoted for a command. It knows nothing
// about himalaya; the caller hands it the server's response as `himalaya
// imap raw` prints it, which is verbatim but for bytes that are not valid
// UTF-8, each run of them printed as U+FFFD (see lossyEnd).
package imapwire

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"slices"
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
		return p.literal(true)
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

// literal reads a literal: {n} or ~{n}, a line break, then n bytes. With
// {lossy}, one that `himalaya imap raw` printed longer than n, bytes of
// it replaced by U+FFFD, is read to its real end (lossyEnd) when the
// declared one is not plainly where the response goes on. Without (a
// literal inside a list, where what follows is not something goesOn
// knows), n is taken at its word.
func (p *parser) literal(lossy bool) ([]byte, bool, error) {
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
	stop := p.pos + n
	if lossy && !p.goesOn(stop) {
		if e, ok := p.lossyEnd(p.pos, n); ok {
			stop = e
		}
	}
	v := p.b[p.pos:stop]
	p.pos = stop
	return v, false, nil
}

// replacement is U+FFFD in UTF-8.
var replacement = []byte("\xef\xbf\xbd")

// replacedMost is how many of the server's bytes one U+FFFD can stand
// for, the longest being a four-byte sequence cut short after three.
const replacedMost = 3

// lossyEnd finds where a literal of {n} bytes starting at {start} really
// ends when `himalaya imap raw` has printed it as UTF-8, bytes that are
// not valid UTF-8 replaced by U+FFFD: three bytes standing for one to
// three of the server's, so the literal is longer than the server said.
// Of the ends that agree with {n} that way, it takes the first where the
// response plainly goes on (goesOn). False when none does -- always so
// when the literal holds no U+FFFD, since then only {n} agrees.
func (p *parser) lossyEnd(start, n int) (int, bool) {
	// lo and hi are how many of the server's bytes b[start:i] stood for,
	// at fewest and at most.
	lo, hi := 0, 0
	for i := start; lo <= n; {
		if n <= hi && i > start+n && p.goesOn(i) {
			return i, true
		}
		if i >= len(p.b) {
			break
		}
		if bytes.HasPrefix(p.b[i:], replacement) {
			lo, hi, i = lo+1, hi+replacedMost, i+len(replacement)
		} else {
			lo, hi, i = lo+1, hi+1, i+1
		}
	}
	return 0, false
}

// goesOn reports whether b[at:] plainly goes on after a value of a FETCH
// response: a space and the next item (startsFetchItem), or ")" ending
// the line and then what can follow a response (startsResponse). Both
// are strict, and in the upper case servers send, so that text inside a
// message practically never looks like it: lossyEnd would cut the
// message short there.
func (p *parser) goesOn(at int) bool {
	rest := p.b[at:]
	if after, ok := bytes.CutPrefix(rest, []byte(" ")); ok {
		return startsFetchItem(after)
	}
	after, ok := bytes.CutPrefix(rest, []byte(")\r\n"))
	return ok && startsResponse(after)
}

// The FETCH response items a value can be followed by, each as far as
// its value's first byte tells it from text: those whose value opens
// with a fixed byte, written out with it; those whose value is a number;
// and those whose value is a string.
var (
	fetchItemOpenings = []string{"BODY[", "BODY (", "BODYSTRUCTURE (", "BINARY[",
		"BINARY.SIZE[", "ENVELOPE (", "FLAGS (", "MODSEQ (", `INTERNALDATE "`,
		"X-GM-LABELS ("}
	fetchNumberItems = []string{"UID ", "RFC822.SIZE ", "X-GM-MSGID ", "X-GM-THRID "}
	fetchStringItems = []string{"RFC822 ", "RFC822.HEADER ", "RFC822.TEXT "}
)

// startsFetchItem reports whether b starts with a FETCH response item:
// its name, in upper case, and the first byte of its value (see
// fetchItemOpenings and the lists after it).
func startsFetchItem(b []byte) bool {
	for _, opening := range fetchItemOpenings {
		if bytes.HasPrefix(b, []byte(opening)) {
			return true
		}
	}
	for _, name := range fetchNumberItems {
		if v, ok := bytes.CutPrefix(b, []byte(name)); ok {
			return len(v) > 0 && isDigit(v[0])
		}
	}
	for _, name := range fetchStringItems {
		if v, ok := bytes.CutPrefix(b, []byte(name)); ok {
			return len(v) > 0 && (v[0] == '{' || v[0] == '"')
		}
	}
	return false
}

// The untagged responses a server may send after a FETCH response: those
// that come after a message number, and those that come on their own.
var (
	numberedResponses = []string{"FETCH", "EXISTS", "EXPUNGE", "RECENT"}
	plainResponses    = []string{"OK", "NO", "BAD", "BYE", "FLAGS", "CAPABILITY",
		"SEARCH", "ESEARCH", "STATUS", "LIST", "LSUB", "ENABLED", "VANISHED"}
)

// startsResponse reports whether b, what follows a FETCH response's
// line, is what a server sends there: nothing more; another untagged
// response, "* " and a name it is known by, after a number for those
// that have one; or a tagged completion, a tag holding a digit (as this
// plugin's, and most clients', do), then OK, NO or BAD. All in upper
// case. A completion whose tag has no digit is not recognized: "That's
// OK" is too likely a line of a message.
func startsResponse(b []byte) bool {
	if len(bytes.TrimSpace(b)) == 0 {
		return true
	}
	line, _, _ := bytes.Cut(b, []byte("\r\n"))
	first, rest, _ := strings.Cut(string(line), " ")
	second, rest, _ := strings.Cut(rest, " ")
	if first == "*" {
		if isNumber(second) {
			third, _, _ := strings.Cut(rest, " ")
			return slices.Contains(numberedResponses, third)
		}
		return slices.Contains(plainResponses, second)
	}
	return isTag(first) && (second == "OK" || second == "NO" || second == "BAD")
}

// isDigit reports whether c is an ASCII digit.
func isDigit(c byte) bool { return c >= '0' && c <= '9' }

// isNumber reports whether s is ASCII digits, at least one.
func isNumber(s string) bool {
	for i := 0; i < len(s); i++ {
		if !isDigit(s[i]) {
			return false
		}
	}
	return s != ""
}

// isTag reports whether s can be the tag of a completion as
// startsResponse takes one: ASCII letters, digits, "." , "-" and "_"
// only, at least one of them a digit.
func isTag(s string) bool {
	digit := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case isDigit(c):
			digit = true
		case c >= 'A' && c <= 'Z', c >= 'a' && c <= 'z', c == '.', c == '-', c == '_':
		default:
			return false
		}
	}
	return digit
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
			if _, _, err := p.literal(false); err != nil {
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
