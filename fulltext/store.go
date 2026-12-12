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
	"github.com/blevesearch/bleve/v2/search/query"
	"go.etcd.io/bbolt"
)

// Doc is one indexed message.
type Doc struct {
	Account string `json:"account"`
	Mailbox string `json:"mailbox"`
	ID      string `json:"id"`
	Subject string `json:"subject"`
	From    string `json:"from"`
	Date    string `json:"date"`
	Body    string `json:"body"`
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
	idx, err := bleve.OpenUsing(path, map[string]any{"bolt_timeout": openTimeout})
	if errors.Is(err, bleve.ErrorIndexPathDoesNotExist) {
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return nil, fmt.Errorf("creating %s: %w", filepath.Dir(path), err)
		}
		idx, err = bleve.New(path, bleve.NewIndexMapping())
	}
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
	return idx.Index(docID(d.Mailbox, d.ID), d)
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
	combined := bleve.NewConjunctionQuery(liveQuery(query), bleve.NewDocIDQuery(ids))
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

// matchBodyInMailboxMaxScanned bounds how many of an account's own
// bleve hits MatchBodyInMailbox will page through looking for mailbox's
// own share of them, so a query that happens to match overwhelmingly in
// other mailboxes of the same account (another mailbox's own archive,
// say) cannot make this scan the account's entire index.
const matchBodyInMailboxMaxScanned = 5000

// MatchBodyInMailbox runs liveQuery(query) against account's index,
// restricted to mailbox: used for a finder's "search this whole
// mailbox's indexed history" mode, where the hit set is not already
// known up front the way MatchDocs's is. The mailbox restriction is
// applied here, in Go, by exact string match on the result rather than
// as part of the bleve query itself: the default index mapping analyzes
// the "mailbox" field as text the same as every other field, so a
// phrase/term query against it can be imprecise (e.g. matching
// "INBOX/Archive" when asked for "INBOX"). Since that restriction only
// happens after bleve's own top-N cutoff, a single unpaged search for
// {limit} hits can come back with none at all for {mailbox} if another
// mailbox of the same account dominates the account-wide ranking (a
// live, prefix-matched one- or two-letter query is especially prone to
// this); paging through bleve's own ranking in {limit}-sized batches
// (rather than asking for a single huge one upfront, wasteful for the
// overwhelmingly common case where {mailbox} already has {limit} worth
// within the first batch) until either {limit} of {mailbox}'s own hits
// are found or matchBodyInMailboxMaxScanned is reached fixes that.
func (s *Store) MatchBodyInMailbox(account, mailbox, query string, limit int) ([]SearchResult, error) {
	idx, err := s.index(account)
	if err != nil {
		return nil, err
	}
	q := liveQuery(query)
	out := make([]SearchResult, 0, limit)
	from := 0
	for len(out) < limit && from < matchBodyInMailboxMaxScanned {
		req := bleve.NewSearchRequestOptions(q, limit, from, false)
		req.Fields = []string{"mailbox", "id", "subject", "from", "date"}
		res, err := idx.Search(req)
		if err != nil {
			return nil, err
		}
		if len(res.Hits) == 0 {
			break
		}
		for _, hit := range res.Hits {
			m := fieldString(hit.Fields["mailbox"])
			if m != mailbox {
				continue
			}
			out = append(out, SearchResult{
				Mailbox: m,
				ID:      fieldString(hit.Fields["id"]),
				Subject: fieldString(hit.Fields["subject"]),
				From:    fieldString(hit.Fields["from"]),
				Date:    fieldString(hit.Fields["date"]),
			})
			if len(out) >= limit {
				break
			}
		}
		from += len(res.Hits)
		if uint64(from) >= res.Total {
			break
		}
	}
	return out, nil
}

// liveQuery builds a query for free-typed, not-yet-finished text: every
// word but the last must match (bleve's own analyzer-tokenized match,
// not a literal substring), and the last word is a prefix match, so a
// result appears while it is still being typed rather than only once
// the word is complete. A bare bleve.NewMatchQuery(text) will not do for
// this: it ORs its words together, so typing more narrows nothing, the
// opposite of what a live, narrows-as-you-type search needs.
//
// CJK text (no spaces to split words on) still only ever matches
// whatever the default analyzer tokenized it as when indexed (one
// character at a time): a known, accepted limitation, not something
// this function tries to work around.
func liveQuery(text string) query.Query {
	words := strings.Fields(text)
	if len(words) == 0 {
		return bleve.NewMatchAllQuery()
	}
	qs := make([]query.Query, 0, len(words))
	for _, w := range words[:len(words)-1] {
		qs = append(qs, bleve.NewMatchQuery(w))
	}
	qs = append(qs, bleve.NewPrefixQuery(strings.ToLower(words[len(words)-1])))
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
