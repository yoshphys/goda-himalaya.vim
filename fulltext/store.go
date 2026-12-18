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
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/blevesearch/bleve/v2"
	"github.com/blevesearch/bleve/v2/analysis"
	"github.com/blevesearch/bleve/v2/mapping"
	"github.com/blevesearch/bleve/v2/search/query"
	"go.etcd.io/bbolt"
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
	// this status describes. himalaya has no cheap way to report a
	// mailbox's total message count upfront, so there is no "out of N".
	Indexed int  `json:"indexed"`
	Running bool `json:"running"`
	// Error is why the run stopped early ("" if it did not, or is still
	// running). Messages that merely failed to fetch or parse one by one
	// are skipped, not reported here.
	Error string `json:"error"`
}

// openFailure remembers one account's own failed bleve.OpenUsing/New
// (never a baseDir/account-name validation error -- see index()'s own
// doc comment on openFailed), so a second Vim's worth of searches
// against an account some other process is actively holding the lock
// on does not pay openTimeout's own wait on every single one of them.
type openFailure struct {
	err   error
	until time.Time
}

// Store manages one bleve index per account, opened lazily and kept open
// until Close.
type Store struct {
	// mu guards indexes, baseDir and openFailed. Opening an index may
	// wait on another process's lock (see openTimeout), so it is not
	// the same lock as progressMu: GetStatus must never wait on an
	// index being opened.
	mu      sync.Mutex
	indexes map[string]bleve.Index
	// baseDir is where every account's index lives, {baseDir}/{account}/
	// bleve.index (see SetBaseDir); picking a default (e.g. falling back
	// to the user's cache dir when the caller never sets this) is not
	// this package's own concern -- see index_dir in goda_himalaya#config(),
	// which always sends one.
	baseDir string
	// openFailed remembers a recent bleve.OpenUsing/New failure per
	// account (see openFailureWindow), so index() can fail fast
	// instead of waiting openTimeout out again on every call in the
	// meantime -- cleared on that account's own next success, or
	// outright by SetBaseDir (a new base directory invalidates
	// whatever reason the old one failed for).
	openFailed map[string]openFailure
	// now is time.Now, overridable by tests so they never need an
	// actual time.Sleep to exercise openFailureWindow's own boundary.
	now func() time.Time

	progressMu sync.Mutex
	progress   map[string]Status
}

// NewStore returns an empty Store; indexes are opened on first use.
func NewStore() *Store {
	return &Store{indexes: map[string]bleve.Index{}, progress: map[string]Status{},
		openFailed: map[string]openFailure{}, now: time.Now}
}

// SetBaseDir sets where every account's index lives from here on:
// {dir}/{account}/bleve.index. See index_dir in goda_himalaya#config(), which
// resends this on every call; an account whose index is already open
// under a previous value (see Store's own indexes cache) keeps using it
// for the rest of this process's life regardless -- set it before that
// account's index is actually touched for the first time. Also clears
// every remembered openFailed entry: whatever base directory they
// failed against is no longer the one in effect.
func (s *Store) SetBaseDir(dir string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.baseDir = dir
	s.openFailed = map[string]openFailure{}
}

func indexDir(base, account string) string {
	return filepath.Join(base, account, "bleve.index")
}

// validAccountDirName reports whether account is safe to use as a
// single path component under baseDir: non-empty, not "." or "..",
// and free of any path separator (checking for "\" too even outside
// Windows, so a name valid on one platform does not quietly misbehave
// on another) or NUL. Rejected outright rather than sanitized (e.g.
// filepath.Base, which maps ".."/"a/.." back to ".." itself, not a
// safe name) -- account names are user/config-chosen, not from mail
// content, so a reject here means a config mistake, not an attack;
// rejecting keeps distinct bad names from silently colliding onto the
// same directory the way escaping them could.
func validAccountDirName(account string) bool {
	if account == "" || account == "." || account == ".." {
		return false
	}
	return !strings.ContainsAny(account, "/\\\x00")
}

// openTimeout bounds how long opening an existing index waits for
// another process (e.g. a second Vim's copy of this plugin) to
// release its lock. Short, not generous: the other side of that lock
// is a live process actively using it, not something expected to let
// go within a search's own keystroke-to-keystroke budget, and
// openFailureWindow below (not a long wait here) is what actually
// keeps repeated searches from each paying this out in full one after
// another.
const openTimeout = "250ms"

// openFailureWindow bounds how long index() keeps failing fast with a
// bleve.OpenUsing/New failure's own remembered error, instead of
// trying again. Long enough that a live full-text search (one call
// per keystroke) does not pay openTimeout out again and again for as
// long as another process keeps holding the lock; short enough that
// closing that other process lets the next search recover well within
// one real editing session, with no restart needed.
const openFailureWindow = 30 * time.Second

func (s *Store) index(account string) (bleve.Index, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if idx, ok := s.indexes[account]; ok {
		return idx, nil
	}
	// baseDir empty (SetBaseDir never called this process) or relative
	// both resolve against the Go process's own current directory --
	// see SetBaseDir's own doc comment: the caller (goda_himalaya#config(),
	// resent on every plugin (re)start -- see s:start() in
	// autoload/goda_himalaya.vim) always sends an absolute one, but a
	// caller that has not yet, or ever, must not silently scatter an
	// index into wherever this process happened to be started from.
	// Never remembered in openFailed: a config mistake like this
	// should start working again the moment it is fixed, not sit
	// behind openFailureWindow's own wait too.
	if s.baseDir == "" || !filepath.IsAbs(s.baseDir) {
		return nil, fmt.Errorf("the full-text index has no base directory configured yet (got %q): see goda_himalaya#config()", s.baseDir)
	}
	if !validAccountDirName(account) {
		return nil, fmt.Errorf("the full-text index refuses this account name: %q", account)
	}
	if fail, ok := s.openFailed[account]; ok && s.now().Before(fail.until) {
		return nil, fail.err
	}
	path := indexDir(s.baseDir, account)
	idx, err := openOrCreate(path)
	if err != nil {
		if errors.Is(err, bbolt.ErrTimeout) {
			err = fmt.Errorf("another process (another Vim's copy of this plugin?) is holding the full-text index for %q open", account)
		} else {
			err = fmt.Errorf("opening the full-text index for %q: %w", account, err)
		}
		s.openFailed[account] = openFailure{err: err, until: s.now().Add(openFailureWindow)}
		return nil, err
	}
	delete(s.openFailed, account)
	s.indexes[account] = idx
	return idx, nil
}

// openOrCreate opens the index at path, creating it with indexMapping if
// there is none, and building it again from nothing if it was made with
// another schemaVersion (see there): a stale index cannot answer this
// version's queries, and everything in it can be fetched again.
func openOrCreate(path string) (bleve.Index, error) {
	idx, err := bleve.OpenUsing(path, map[string]any{"bolt_timeout": openTimeout})
	if err == nil {
		v, verr := idx.GetInternal(schemaKey)
		if verr == nil && string(v) == schemaVersion {
			return idx, nil
		}
		idx.Close()
		if verr != nil {
			return nil, fmt.Errorf("reading the full-text index's schema version: %w", verr)
		}
		if err := os.RemoveAll(path); err != nil {
			return nil, fmt.Errorf("removing an outdated full-text index: %w", err)
		}
	} else if !errors.Is(err, bleve.ErrorIndexPathDoesNotExist) {
		return nil, err
	}
	// 0700: the index holds message bodies.
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, fmt.Errorf("creating %s: %w", filepath.Dir(path), err)
	}
	m, err := indexMapping()
	if err != nil {
		return nil, err
	}
	idx, err = bleve.New(path, m)
	if err != nil {
		return nil, err
	}
	if err := idx.SetInternal(schemaKey, []byte(schemaVersion)); err != nil {
		idx.Close()
		return nil, err
	}
	return idx, nil
}

func docID(mailbox, id string) string {
	return mailbox + "/" + id
}

// Has reports whether message id, in mailbox, is already indexed.
func (s *Store) Has(account, mailbox, id string) (bool, error) {
	idx, err := s.index(account)
	if err != nil {
		return false, err
	}
	doc, err := idx.Document(docID(mailbox, id))
	if err != nil {
		return false, err
	}
	return doc != nil, nil
}

// Index adds or replaces d.
func (s *Store) Index(d Doc) error {
	idx, err := s.index(d.Account)
	if err != nil {
		return err
	}
	return idx.Index(docID(d.Mailbox, d.ID), toIndexDoc(d))
}

// Delete removes message id, in mailbox, from account's index -- a no-op,
// not an error, if it was never indexed to begin with. Used to keep the
// index honest after a move or delete (see auto_index in
// goda_himalaya#config()): Index alone would otherwise leave a moved
// message's old (mailbox, id) doc behind, pointing at wherever it used
// to be rather than where it now is or that it is gone at all.
func (s *Store) Delete(account, mailbox, id string) error {
	idx, err := s.index(account)
	if err != nil {
		return err
	}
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

// Close closes every index opened so far.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var errs []error
	for account, idx := range s.indexes {
		if err := idx.Close(); err != nil {
			errs = append(errs, fmt.Errorf("closing the full-text index for %q: %w", account, err))
		}
		delete(s.indexes, account)
	}
	return errors.Join(errs...)
}

// SearchResult is one hit, with a plain-text body snippet around the match.
type SearchResult struct {
	Mailbox string `json:"mailbox"`
	ID      string `json:"id"`
	Subject string `json:"subject"`
	From    string `json:"from"`
	Date    string `json:"date"`
	Snippet string `json:"snippet"`
}

// Search runs query (bleve's own query string syntax, e.g. `body:foo
// subject:bar`, see bleve.NewQueryStringQuery) against account's index,
// most relevant first, each hit carrying a body snippet around the match.
func (s *Store) Search(account, query string, limit int) ([]SearchResult, error) {
	idx, err := s.index(account)
	if err != nil {
		return nil, err
	}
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
	idx, err := s.index(account)
	if err != nil {
		return nil, err
	}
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
	idx, err := s.index(account)
	if err != nil {
		return nil, err
	}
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
