package fulltext

import (
	"net/mail"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/blevesearch/bleve/v2"
	"github.com/blevesearch/bleve/v2/analysis/analyzer/custom"
	"github.com/blevesearch/bleve/v2/analysis/char/regexp"
	"github.com/blevesearch/bleve/v2/analysis/lang/cjk"
	"github.com/blevesearch/bleve/v2/analysis/token/lowercase"
	"github.com/blevesearch/bleve/v2/analysis/tokenizer/unicode"
	"github.com/blevesearch/bleve/v2/mapping"
)

// schemaVersion is stamped into every index this package creates (see
// schemaKey). An index carrying any other value -- or none, as every
// index made before the stamp existed -- was built with a different
// mapping, so its terms cannot be searched with this one's queries: it
// is removed and built again from nothing (see Store.index). Bump this
// whenever indexMapping or what Store.Index puts in a field changes.
const schemaVersion = "2"

// schemaKey is where schemaVersion lives, in the index's own internal
// key/value storage (bleve.Index.SetInternal), not in any document.
var schemaKey = []byte("goda_himalaya.schema")

// Field names, as stored in the index and named in queries.
const (
	fieldMailbox     = "mailbox"
	fieldID          = "id"
	fieldMessageID   = "message_id"
	fieldSubject     = "subject"
	fieldFrom        = "from"
	fieldTo          = "to"
	fieldCc          = "cc"
	fieldAttachments = "attachments"
	fieldBody        = "body"
	fieldDate        = "date"
	fieldTime        = "time"
	fieldBodySkipped = "body_skipped"
)

// textAnalyzer is the analyzer for every free-text field: bleve's own
// cjk analyzer, which keeps a Latin-script word whole (lowercased),
// folds full-width and half-width forms together, and splits a run of
// kanji, hiragana or katakana into overlapping two-character terms
// ("会議室" -> 会議, 議室). Japanese has no spaces to split words on,
// so this is what lets any two or more characters of a word find it,
// names and jargon a dictionary would not know included. A lone CJK
// character stays a one-character term (see liveQuery for what that
// means for a query).
const textAnalyzer = cjk.AnalyzerName

// filenameAnalyzer is textAnalyzer for attachment file names, which
// first turns '.', '_' and '-' into spaces: Unicode word breaking keeps
// "slides_v2.pdf" together as "slides_v2" and "pdf", so "slides" would
// otherwise only ever be found as a prefix.
const filenameAnalyzer = "goda_himalaya_filename"

// textFields are the fields a live query (liveQuery) looks for its
// words in, each with the analyzer that indexed it.
var textFields = []struct{ name, analyzer string }{
	{fieldSubject, textAnalyzer},
	{fieldFrom, textAnalyzer},
	{fieldTo, textAnalyzer},
	{fieldCc, textAnalyzer},
	{fieldAttachments, filenameAnalyzer},
	{fieldBody, textAnalyzer},
}

// maxBodyBytes caps how much of one message's body is indexed (and
// stored, for snippets): enough for any written message, not for a
// pasted log or a mailing-list digest to grow the index without bound.
const maxBodyBytes = 256 << 10

// toIndexDoc is what is actually indexed for d, keyed by the field
// names above. A map rather than a struct, so a field with nothing in it
// (no parsable date, above all) is left out instead of indexed as its
// zero value.
func toIndexDoc(d Doc) map[string]any {
	doc := map[string]any{
		fieldMailbox: d.Mailbox,
		fieldID:      d.ID,
		fieldSubject: d.Subject,
		fieldFrom:    d.From,
		fieldBody:    truncateUTF8(d.Body, maxBodyBytes),
		fieldDate:    d.Date,
	}
	set := func(name, v string) {
		if v != "" {
			doc[name] = v
		}
	}
	set(fieldMessageID, strings.Trim(strings.TrimSpace(d.MessageID), "<>"))
	set(fieldTo, d.To)
	set(fieldCc, d.Cc)
	set(fieldAttachments, strings.Join(d.Attachments, "\n"))
	if t := parseDate(d.Date); !t.IsZero() {
		doc[fieldTime] = t
	}
	if d.BodySkipped {
		doc[fieldBodySkipped] = true
	}
	return doc
}

// truncateUTF8 cuts s to at most n bytes without splitting a character.
func truncateUTF8(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// parseDate reads a Doc's Date: RFC 3339 as himalaya's own envelope
// listing gives it, or an RFC 5322 Date: header as a raw message does.
// The zero time when it is neither, which leaves the time field out.
func parseDate(s string) time.Time {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}
	}
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		return t
	}
	if t, err := mail.ParseDate(s); err == nil {
		return t
	}
	return time.Time{}
}

// indexMapping is the explicit mapping every index is created with:
// free text through textAnalyzer (filenameAnalyzer for attachments),
// with term vectors so a query can ask for words in order and a hit
// can carry a highlighted snippet; mailbox, ids and Message-ID as exact
// keywords, so a query can restrict to them precisely; the date as a
// datetime, for ranges and sorting. Nothing outside these fields is
// indexed.
func indexMapping() (*mapping.IndexMappingImpl, error) {
	m := bleve.NewIndexMapping()
	m.DefaultAnalyzer = textAnalyzer
	if err := m.AddCustomCharFilter("goda_himalaya_filename_punct", map[string]any{
		"type":    regexp.Name,
		"regexp":  `[._\-]`,
		"replace": " ",
	}); err != nil {
		return nil, err
	}
	if err := m.AddCustomAnalyzer(filenameAnalyzer, map[string]any{
		"type":          custom.Name,
		"char_filters":  []string{"goda_himalaya_filename_punct"},
		"tokenizer":     unicode.Name,
		"token_filters": []string{cjk.WidthName, lowercase.Name, cjk.BigramName},
	}); err != nil {
		return nil, err
	}

	text := func(analyzer string) *mapping.FieldMapping {
		f := bleve.NewTextFieldMapping()
		f.Analyzer = analyzer
		f.Store = true
		f.IncludeTermVectors = true
		f.IncludeInAll = true
		return f
	}
	keyword := func() *mapping.FieldMapping {
		f := bleve.NewKeywordFieldMapping()
		f.Store = true
		f.IncludeInAll = false
		f.IncludeTermVectors = false
		return f
	}

	doc := bleve.NewDocumentStaticMapping()
	doc.AddFieldMappingsAt(fieldMailbox, keyword())
	doc.AddFieldMappingsAt(fieldID, keyword())
	doc.AddFieldMappingsAt(fieldMessageID, keyword())
	for _, f := range textFields {
		doc.AddFieldMappingsAt(f.name, text(f.analyzer))
	}
	date := bleve.NewTextFieldMapping()
	date.Index = false
	date.Store = true
	date.IncludeInAll = false
	date.IncludeTermVectors = false
	doc.AddFieldMappingsAt(fieldDate, date)
	t := bleve.NewDateTimeFieldMapping()
	t.Store = true
	t.IncludeInAll = false
	doc.AddFieldMappingsAt(fieldTime, t)
	skipped := bleve.NewBooleanFieldMapping()
	skipped.Store = true
	skipped.IncludeInAll = false
	doc.AddFieldMappingsAt(fieldBodySkipped, skipped)

	m.DefaultMapping = doc
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}
