package main

import (
	"fmt"
	"strings"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// The compose buffer's text format, both ways: formatDraft renders a
// prefilled draft into buffer lines, parseDraft reads the (user-edited)
// lines back. Kept together, and here rather than in Vim script, so the
// format has exactly one definition and real tests.
//
// The format: a header block of "Name: value" lines, a blank line, then
// the body, verbatim.
//
//	From: Me <me@example.com>
//	To: a@example.com, "Doe, John" <john@example.com>
//	Cc:
//	Bcc:
//	Subject: Hello
//	Attach: ~/report.pdf
//	 ~/chart.png
//
//	body...
//
// From is shown for information only and never read back (the account's
// own identity always sends). A header line starting with a space or tab
// continues the one before it, so a long To: may be wrapped. Attach is
// the files to attach, one path to a line, its own or a continuation:
// a path may hold commas and blanks, so it is neither split nor joined.

// draftLayout is formatDraft's result: the buffer lines, and the 1-based
// line the body starts on (where the cursor goes once they are shown).
type draftLayout struct {
	Lines    []string `json:"lines"`
	BodyLine int      `json:"bodyLine"`
}

// draftEdit is parseDraft's result: the fields a user may edit.
type draftEdit struct {
	To      []string `json:"to"`
	Cc      []string `json:"cc"`
	Bcc     []string `json:"bcc"`
	Subject string   `json:"subject"`
	// Attach is the paths of the files to attach, as written: resolving
	// them is the Vim side's, whose working directory they are relative
	// to.
	Attach []string `json:"attach"`
	Body   string   `json:"body"`
}

func formatDraft(d himalayacli.DraftFields) draftLayout {
	lines := []string{
		"From: " + d.From,
		"To: " + strings.Join(d.To, ", "),
		"Cc: " + strings.Join(d.Cc, ", "),
		"Bcc: " + strings.Join(d.Bcc, ", "),
		"Subject: " + d.Subject,
		"Attach: ",
		"",
	}
	bodyLine := len(lines) + 1
	body := strings.ReplaceAll(d.Body, "\r\n", "\n")
	body = strings.TrimSuffix(body, "\n")
	lines = append(lines, strings.Split(body, "\n")...)
	return draftLayout{Lines: lines, BodyLine: bodyLine}
}

func parseDraft(lines []string) (draftEdit, error) {
	sep := -1
	for i, l := range lines {
		if strings.TrimSpace(l) == "" {
			sep = i
			break
		}
	}
	if sep < 0 {
		return draftEdit{}, fmt.Errorf("draft: no blank line separating the headers from the body")
	}

	var (
		// Attach is a list even when empty: the Vim side walks it.
		d      = draftEdit{Attach: []string{}}
		name   string // the header the last line belonged to
		values = map[string]string{}
	)
	// attach adds the path a line of the Attach field holds, if any.
	attach := func(v string) {
		if p := strings.TrimSpace(v); p != "" {
			d.Attach = append(d.Attach, p)
		}
	}
	for i, l := range lines[:sep] {
		if l[0] == ' ' || l[0] == '\t' {
			if name == "" {
				return draftEdit{}, fmt.Errorf("draft: line %d: continuation line with no header before it", i+1)
			}
			if name == "attach" {
				attach(l)
			} else {
				values[name] += " " + strings.TrimSpace(l)
			}
			continue
		}
		k, v, ok := strings.Cut(l, ":")
		if !ok || k == "" || strings.ContainsAny(k, " \t") {
			return draftEdit{}, fmt.Errorf("draft: line %d: not a \"Name: value\" header line: %q", i+1, l)
		}
		name = strings.ToLower(k)
		switch name {
		case "from", "to", "cc", "bcc", "subject", "attach":
		default:
			// Better than silently dropping, e.g., a misspelt "Too:".
			return draftEdit{}, fmt.Errorf("draft: line %d: unknown header %q (want To, Cc, Bcc, Subject or Attach)", i+1, k)
		}
		if _, dup := values[name]; dup {
			return draftEdit{}, fmt.Errorf("draft: line %d: header %q given twice", i+1, k)
		}
		values[name] = strings.TrimSpace(v)
		if name == "attach" {
			attach(v)
		}
	}

	d.To = splitAddresses(values["to"])
	d.Cc = splitAddresses(values["cc"])
	d.Bcc = splitAddresses(values["bcc"])
	d.Subject = values["subject"]
	d.Body = strings.Join(lines[sep+1:], "\n")
	return d, nil
}

// splitAddresses splits a comma-separated address list, keeping commas
// inside a quoted display name ("Doe, John" <john@example.com>), an
// angle-bracketed address or a (comment) intact. Each address is trimmed
// but otherwise left exactly as written.
func splitAddresses(s string) []string {
	var (
		out     []string
		start   int
		quoted  bool
		escaped bool
		angle   int
		comment int
	)
	flush := func(end int) {
		if a := strings.TrimSpace(s[start:end]); a != "" {
			out = append(out, a)
		}
		start = end + 1
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case escaped:
			escaped = false
		case c == '\\' && (quoted || comment > 0):
			escaped = true
		case c == '"' && comment == 0:
			quoted = !quoted
		case quoted:
		case c == '(':
			comment++
		case c == ')' && comment > 0:
			comment--
		case comment > 0:
		case c == '<':
			angle++
		case c == '>' && angle > 0:
			angle--
		case c == ',' && angle == 0:
			flush(i)
		}
	}
	flush(len(s))
	return out
}
