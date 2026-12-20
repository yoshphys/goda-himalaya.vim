// Package fulltext is a persistent, per-account full-text index of message
// bodies (blevesearch/bleve), built incrementally in the background since
// himalaya itself keeps no local index and `envelope list` carries headers
// only. It knows nothing about the himalaya CLI; the caller feeds it
// already-fetched envelopes and bodies.
package fulltext

import (
	"errors"
	"fmt"
	"html"
	"strings"
	"time"

	"github.com/blevesearch/bleve/v2"
	"github.com/blevesearch/bleve/v2/analysis"
	"github.com/blevesearch/bleve/v2/mapping"
	"github.com/blevesearch/bleve/v2/search/query"
)

// Doc is one indexed message. Account picks the index (one per account)
// and is not itself indexed.
type Doc struct {
	Account string `json:"account"`
	Mailbox string `json:"mailbox"`
	ID      string `json:"id"`
	// MessageID is the Message-ID header, angle brackets optional: the
	// same message filed in several mailboxes (a Gmail label is one)
	// shares it, which is how a caller can tell those hits apart from
	// distinct messages.
	MessageID string `json:"messageId"`
	Subject   string `json:"subject"`
	// From, To and Cc are the headers as decoded text, display names
	// and addresses both, so either finds the message.
	From string `json:"from"`
	To   string `json:"to"`
	Cc   string `json:"cc"`
	// Date is RFC 3339 or an RFC 5322 Date: header; either is also
	// indexed as a time (see parseDate).
	Date string `json:"date"`
	// Attachments are the attachments' file names.
	Attachments []string `json:"attachments"`
	Body        string   `json:"body"`
	// BodySkipped marks a message indexed without its body (too large
	// to fetch, say): only its headers and file names can find it.
	BodySkipped bool `json:"bodySkipped"`
}

// Status is a mailbox's indexing progress, as last left by Store.SetStatus.
type Status struct {
	// Indexed is how many messages have been indexed so far in the run
	// this status describes.
	Indexed int `json:"indexed"`
	// Total is how many the run set out to index, 0 when it cannot tell
	// (an account with no IMAP backend, read message by message).
	Total   int  `json:"total"`
	Running bool `json:"running"`
	// Unreadable is how many messages of the mailbox could not be
	// fetched or parsed (retried by later runs, then given up on).
	Unreadable int `json:"unreadable"`
	// Error is why the run stopped early ("" if it did not, or is still
	// running). Messages that merely failed to fetch or parse one by one
	// are skipped, not reported here.
	Error string `json:"error"`
}

func docID(mailbox, id string) string {
	return mailbox + "/" + id
}

// Has reports whether message id, in mailbox, is already indexed.
func (s *Store) Has(account, mailbox, id string) (bool, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return false, nil
		}
		return false, err
	}
	defer release()
	doc, err := idx.Document(docID(mailbox, id))
	if err != nil {
		return false, err
	}
	return doc != nil, nil
}

// Missing returns those of ids, in mailbox, not indexed yet, in their
// given order: one look at the index for a whole page of messages, so a
// caller can fetch what is missing without holding the index meanwhile.
func (s *Store) Missing(account, mailbox string, ids []string) ([]string, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return ids, nil
		}
		return nil, err
	}
	defer release()
	var out []string
	for _, id := range ids {
		doc, err := idx.Document(docID(mailbox, id))
		if err != nil {
			return nil, err
		}
		if doc == nil {
			out = append(out, id)
		}
	}
	return out, nil
}

// Get returns message id of mailbox as account's index holds it, and
// whether it holds it at all. Its Body is what was indexed: at most
// maxBodyBytes, the text of its HTML when it had no plain text, empty
// when BodySkipped.
func (s *Store) Get(account, mailbox, id string) (Doc, bool, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return Doc{}, false, nil
		}
		return Doc{}, false, err
	}
	defer release()
	req := bleve.NewSearchRequestOptions(bleve.NewDocIDQuery([]string{docID(mailbox, id)}), 1, 0, false)
	req.Fields = []string{"*"}
	res, err := idx.Search(req)
	if err != nil {
		return Doc{}, false, err
	}
	if len(res.Hits) == 0 {
		return Doc{}, false, nil
	}
	f := res.Hits[0].Fields
	var attachments []string
	for _, name := range strings.Split(fieldString(f[fieldAttachments]), "\n") {
		if name != "" {
			attachments = append(attachments, name)
		}
	}
	skipped, _ := f[fieldBodySkipped].(bool)
	return Doc{
		Account:     account,
		Mailbox:     mailbox,
		ID:          id,
		MessageID:   fieldString(f[fieldMessageID]),
		Subject:     fieldString(f[fieldSubject]),
		From:        fieldString(f[fieldFrom]),
		To:          fieldString(f[fieldTo]),
		Cc:          fieldString(f[fieldCc]),
		Date:        fieldString(f[fieldDate]),
		Attachments: attachments,
		Body:        fieldString(f[fieldBody]),
		BodySkipped: skipped,
	}, true, nil
}

// Index adds or replaces d.
func (s *Store) Index(d Doc) error {
	return s.IndexBatch(d.Account, []Doc{d})
}

// IndexBatch adds or replaces every one of docs, which must all be
// account's, in one write: bleve applies a batch far faster than as
// many single writes, and the index is held for writing only while it
// does (see acquire).
func (s *Store) IndexBatch(account string, docs []Doc) error {
	if len(docs) == 0 {
		return nil
	}
	idx, release, err := s.acquire(account, true)
	if err != nil {
		return err
	}
	defer release()
	b := idx.NewBatch()
	for _, d := range docs {
		if d.Account != account {
			return fmt.Errorf("IndexBatch: a document for %q in a batch for %q", d.Account, account)
		}
		if err := b.Index(docID(d.Mailbox, d.ID), toIndexDoc(d)); err != nil {
			return err
		}
	}
	if err := idx.Batch(b); err != nil {
		return err
	}
	s.noteContacts(account, docs)
	return nil
}

// Delete removes message id, in mailbox, from account's index -- a no-op,
// not an error, if it was never indexed to begin with. Used to keep the
// index honest after a move or delete (see auto_index in
// goda_himalaya#config()): Index alone would otherwise leave a moved
// message's old (mailbox, id) doc behind, pointing at wherever it used
// to be rather than where it now is or that it is gone at all.
func (s *Store) Delete(account, mailbox, id string) error {
	// Nothing to delete from an account with no index, and no index to
	// create for it.
	if !s.HasIndex(account) {
		return nil
	}
	idx, release, err := s.acquire(account, true)
	if err != nil {
		return err
	}
	defer release()
	return idx.Delete(docID(mailbox, id))
}

func statusKey(account, mailbox string) string {
	return account + "/" + mailbox
}

// TryStart marks mailbox's indexing as running, starting from a fresh
// Status, unless it already is: it reports whether the caller now owns the
// run (and must eventually SetStatus it to Running false). Checking and
// setting under one lock is what keeps two quick calls from both starting
// a run.
func (s *Store) TryStart(account, mailbox string) bool {
	s.progressMu.Lock()
	defer s.progressMu.Unlock()
	key := statusKey(account, mailbox)
	if s.progress[key].Running {
		return false
	}
	s.progress[key] = Status{Running: true}
	return true
}

// SetStatus records mailbox's current indexing progress, read back by
// GetStatus (e.g. for a UI's "indexing: N so far" display).
func (s *Store) SetStatus(account, mailbox string, st Status) {
	s.progressMu.Lock()
	defer s.progressMu.Unlock()
	s.progress[statusKey(account, mailbox)] = st
}

// GetStatus is mailbox's progress as last left by TryStart/SetStatus, the
// zero Status if indexing never ran.
func (s *Store) GetStatus(account, mailbox string) Status {
	s.progressMu.Lock()
	defer s.progressMu.Unlock()
	return s.progress[statusKey(account, mailbox)]
}

// SearchResult is one hit, with a plain-text body snippet around the match.
type SearchResult struct {
	Mailbox string `json:"mailbox"`
	ID      string `json:"id"`
	// MessageID is the Message-ID, angle brackets dropped ("" when the
	// message has none, or the hit did not ask for it).
	MessageID string `json:"messageId"`
	Subject   string `json:"subject"`
	From      string `json:"from"`
	Date      string `json:"date"`
	Snippet   string `json:"snippet"`
}

// MatchAccount runs liveQuery(query) against account's whole index,
// every mailbox of it, newest first, at most {limit} hits: for a
// finder's global mode. A hit's Date is RFC 3339, from the indexed time
// when the message had a parsable date.
func (s *Store) MatchAccount(account, query string, limit int) ([]SearchResult, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
		return nil, err
	}
	defer release()
	req := bleve.NewSearchRequestOptions(liveQuery(idx, query), limit, 0, false)
	req.Fields = []string{fieldMailbox, fieldID, fieldMessageID, fieldSubject, fieldFrom, fieldDate, fieldTime}
	// Newest first, as a mail search is read; the score breaks ties.
	req.SortBy([]string{"-" + fieldTime, "-_score"})
	res, err := idx.Search(req)
	if err != nil {
		return nil, err
	}
	out := make([]SearchResult, 0, len(res.Hits))
	for _, hit := range res.Hits {
		date := fieldString(hit.Fields[fieldDate])
		if t, err := time.Parse(time.RFC3339Nano, fieldString(hit.Fields[fieldTime])); err == nil {
			date = t.Local().Format(time.RFC3339)
		}
		out = append(out, SearchResult{
			Mailbox:   fieldString(hit.Fields[fieldMailbox]),
			ID:        fieldString(hit.Fields[fieldID]),
			MessageID: fieldString(hit.Fields[fieldMessageID]),
			Subject:   fieldString(hit.Fields[fieldSubject]),
			From:      fieldString(hit.Fields[fieldFrom]),
			Date:      date,
		})
	}
	return out, nil
}

// Search runs query (bleve's own query string syntax, e.g. `body:foo
// subject:bar`, see bleve.NewQueryStringQuery) against account's index,
// most relevant first, each hit carrying a body snippet around the match.
func (s *Store) Search(account, query string, limit int) ([]SearchResult, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
		return nil, err
	}
	defer release()
	req := bleve.NewSearchRequestOptions(bleve.NewQueryStringQuery(query), limit, 0, false)
	req.Fields = []string{"mailbox", "id", "subject", "from", "date"}
	req.Highlight = bleve.NewHighlight()
	res, err := idx.Search(req)
	if err != nil {
		return nil, err
	}
	out := make([]SearchResult, 0, len(res.Hits))
	for _, hit := range res.Hits {
		var snippet string
		if frags := hit.Fragments["body"]; len(frags) > 0 {
			snippet = plainFragment(frags[0])
		}
		out = append(out, SearchResult{
			Mailbox: fieldString(hit.Fields["mailbox"]),
			ID:      fieldString(hit.Fields["id"]),
			Subject: fieldString(hit.Fields["subject"]),
			From:    fieldString(hit.Fields["from"]),
			Date:    fieldString(hit.Fields["date"]),
			Snippet: snippet,
		})
	}
	return out, nil
}

// MatchDocs checks which of ids (bleve document ids, "mailbox/id" as
// docID() builds them) match query, via a conjunction of liveQuery(query)
// and a DocIDQuery restricted to exactly those ids. Used for a finder's
// "search within what is already loaded" mode: unlike Search/
// MatchBodyInMailbox's own limit, restricting to a known, bounded id set
// up front means there is no top-N cutoff to silently miss one of them
// under.
func (s *Store) MatchDocs(account string, ids []string, query string) ([]SearchResult, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
		return nil, err
	}
	defer release()
	if len(ids) == 0 {
		return nil, nil
	}
	combined := bleve.NewConjunctionQuery(liveQuery(idx, query), bleve.NewDocIDQuery(ids))
	req := bleve.NewSearchRequestOptions(combined, len(ids), 0, false)
	req.Fields = []string{"mailbox", "id"}
	res, err := idx.Search(req)
	if err != nil {
		return nil, err
	}
	out := make([]SearchResult, 0, len(res.Hits))
	for _, hit := range res.Hits {
		out = append(out, SearchResult{
			Mailbox: fieldString(hit.Fields["mailbox"]),
			ID:      fieldString(hit.Fields["id"]),
		})
	}
	return out, nil
}

// MatchBodyInMailbox runs liveQuery(query) against account's index,
// restricted to mailbox, best first: used for a finder's "search this
// whole mailbox's indexed history" mode, where the hit set is not
// already known up front the way MatchDocs's is. The mailbox is a
// keyword field, matched exactly ("INBOX" never matches
// "INBOX/Archive") inside the query itself, so the top {limit} are all
// mailbox's own.
func (s *Store) MatchBodyInMailbox(account, mailbox, query string, limit int) ([]SearchResult, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
		return nil, err
	}
	defer release()
	in := bleve.NewTermQuery(mailbox)
	in.SetField(fieldMailbox)
	req := bleve.NewSearchRequestOptions(bleve.NewConjunctionQuery(liveQuery(idx, query), in), limit, 0, false)
	req.Fields = []string{fieldMailbox, fieldID, fieldSubject, fieldFrom, fieldDate}
	res, err := idx.Search(req)
	if err != nil {
		return nil, err
	}
	out := make([]SearchResult, 0, len(res.Hits))
	for _, hit := range res.Hits {
		out = append(out, SearchResult{
			Mailbox: fieldString(hit.Fields[fieldMailbox]),
			ID:      fieldString(hit.Fields[fieldID]),
			Subject: fieldString(hit.Fields[fieldSubject]),
			From:    fieldString(hit.Fields[fieldFrom]),
			Date:    fieldString(hit.Fields[fieldDate]),
		})
	}
	return out, nil
}

// liveQuery builds a query for free-typed, not-yet-finished text, as a
// finder sends one per keystroke. Every whitespace-separated word must
// match, in any of textFields (so typing more narrows the hits, unlike a
// bare bleve.NewMatchQuery, which ORs its words), and each word goes
// through the same analyzer as the field it is looked for in, so a query
// is folded and split exactly as the text was:
//
//   - Several terms from one word (a Japanese word's two-character terms,
//     or "Zoom会議"'s "zoom" and "会議") must appear in that order, as a
//     phrase.
//   - The last word's last term, if Latin-script, is a prefix, so a hit
//     shows while the word is still being typed.
//   - A lone CJK character matches nothing on its own: the index holds
//     none (see textAnalyzer), and a prefix over every two-character term
//     it starts would be slow and match too much to be useful. It is
//     dropped from its word; a word that was only that adds no condition,
//     and a query of nothing else matches nothing (the subject and sender
//     matching a finder does on its own still answers then).
func liveQuery(idx bleve.Index, text string) query.Query {
	words := strings.Fields(text)
	if len(words) == 0 {
		return bleve.NewMatchAllQuery()
	}
	m := idx.Mapping()
	var all []query.Query
	for i, w := range words {
		last := i == len(words)-1
		var anyField []query.Query
		for _, f := range textFields {
			if q := wordQuery(m, f.name, f.analyzer, w, last); q != nil {
				anyField = append(anyField, q)
			}
		}
		if len(anyField) > 0 {
			all = append(all, bleve.NewDisjunctionQuery(anyField...))
		}
	}
	if len(all) == 0 {
		return bleve.NewMatchNoneQuery()
	}
	return bleve.NewConjunctionQuery(all...)
}

// wordQuery is liveQuery's query for one word in one field, or nil when
// nothing of the word is left to look for there.
func wordQuery(m mapping.IndexMapping, field, analyzerName, word string, last bool) query.Query {
	a := m.AnalyzerNamed(analyzerName)
	if a == nil {
		return nil
	}
	var terms []string
	var types []analysis.TokenType
	gap := false
	for _, t := range a.Analyze([]byte(word)) {
		if t.Type == analysis.Single {
			gap = true
			continue
		}
		terms = append(terms, string(t.Term))
		types = append(types, t.Type)
	}
	if len(terms) == 0 {
		return nil
	}
	var prefix string
	if last {
		if k := len(types) - 1; types[k] == analysis.AlphaNumeric || types[k] == analysis.Numeric {
			prefix = terms[k]
			terms = terms[:k]
		}
	}
	var qs []query.Query
	switch {
	case len(terms) == 1:
		tq := bleve.NewTermQuery(terms[0])
		tq.SetField(field)
		qs = append(qs, tq)
	case len(terms) > 1 && !gap:
		qs = append(qs, bleve.NewPhraseQuery(terms, field))
	case len(terms) > 1:
		// A dropped lone character left a hole the phrase's positions
		// would not account for: every term, in any order, instead.
		for _, t := range terms {
			tq := bleve.NewTermQuery(t)
			tq.SetField(field)
			qs = append(qs, tq)
		}
	}
	if prefix != "" {
		pq := bleve.NewPrefixQuery(prefix)
		pq.SetField(field)
		qs = append(qs, pq)
	}
	if len(qs) == 1 {
		return qs[0]
	}
	return bleve.NewConjunctionQuery(qs...)
}

// plainFragment turns a fragment of bleve's (default, HTML) highlighter
// back into plain text: its <mark> tags dropped, its HTML escaping undone.
func plainFragment(s string) string {
	s = strings.NewReplacer("<mark>", "", "</mark>", "").Replace(s)
	return html.UnescapeString(s)
}

func fieldString(v any) string {
	s, _ := v.(string)
	return s
}
