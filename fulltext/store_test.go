package fulltext

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

// newTestStore returns a Store whose index for the returned account name
// lives under a throwaway temp directory, removed when the test ends.
func newTestStore(t *testing.T) (*Store, string) {
	t.Helper()
	account := "himalaya-finder-test-" + t.Name()
	s := NewStore()
	// t.TempDir(), not left at baseDir's own zero value (""): that
	// would have indexDir() join account/bleve.index relative to the
	// process's own current directory (wherever `go test` happened to
	// be run from) instead -- scattering a himalaya-finder-test-Test*/
	// bleve.index per test across this package's own directory in the
	// repository (see finder_test.go's own newFinderTestStore for the
	// same bug, already fixed there the same way).
	s.SetBaseDir(t.TempDir())
	t.Cleanup(func() {
		if err := s.Close(); err != nil {
			t.Error(err)
		}
	})
	return s, account
}

func TestMatchDocsFindsKnownDoc(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "a meeting about budgets"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "nothing relevant here"})

	hits, err := s.MatchDocs(account, []string{"INBOX/1", "INBOX/2"}, "meeting")
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 || hits[0].ID != "1" {
		t.Errorf("got %+v", hits)
	}
}

func TestMatchDocsPrefixMatchesMidWord(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "reminder about the meeting"})

	hits, err := s.MatchDocs(account, []string{"INBOX/1"}, "meet")
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 {
		t.Errorf("expected a prefix match on a not-yet-finished word, got %+v", hits)
	}
}

func TestMatchDocsConjunctionNarrowsAsWordsAdd(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "meeting about budgets"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "meeting about lunch"})
	ids := []string{"INBOX/1", "INBOX/2"}

	hits, err := s.MatchDocs(account, ids, "meeting")
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 2 {
		t.Fatalf("one word: got %+v, want both", hits)
	}

	hits, err = s.MatchDocs(account, ids, "meeting budg")
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 || hits[0].ID != "1" {
		t.Errorf("two words (AND, not OR): got %+v, want just id 1", hits)
	}
}

func TestMatchDocsRestrictedToGivenIDs(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "meeting notes"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "Archive", ID: "2", Body: "meeting notes"})

	hits, err := s.MatchDocs(account, []string{"INBOX/1"}, "meeting")
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 || hits[0].Mailbox != "INBOX" {
		t.Errorf("got %+v, want only the given id even though another mailbox also matches", hits)
	}
}

func TestMatchBodyInMailboxFiltersByExactMailbox(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Subject: "s1", From: "a@example.com", Date: "2026-01-01", Body: "quarterly budget meeting"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "Archive", ID: "2", Subject: "s2", From: "b@example.com", Date: "2026-01-02", Body: "quarterly budget meeting"})

	hits, err := s.MatchBodyInMailbox(account, "INBOX", "budget", 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 || hits[0].ID != "1" || hits[0].Subject != "s1" {
		t.Errorf("got %+v", hits)
	}
}

func TestMatchBodyInMailboxNoMatch(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "hello world"})

	hits, err := s.MatchBodyInMailbox(account, "INBOX", "nonexistentword", 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 0 {
		t.Errorf("got %+v", hits)
	}
}

func mustIndex(t *testing.T, s *Store, d Doc) {
	t.Helper()
	if err := s.Index(d); err != nil {
		t.Fatal(err)
	}
}

// The actual bug this guards against: a Store nobody ever called
// SetBaseDir on would otherwise resolve indexDir's own relative
// "account/bleve.index" against the Go process's own current
// directory, scattering an index into wherever `go test` (or the real
// plugin binary) happened to be started from. index() must refuse
// instead, not silently fall back to that.
func TestIndexRejectsUnsetBaseDir(t *testing.T) {
	s := NewStore()
	t.Cleanup(func() { s.Close() })
	if err := s.Index(Doc{Account: "acct", Mailbox: "INBOX", ID: "1"}); err == nil {
		t.Error("baseDir never set: want an error, got none")
	}
	if _, err := s.Has("acct", "INBOX", "1"); err == nil {
		t.Error("baseDir never set: want an error, got none")
	}
	if _, err := s.MatchDocs("acct", []string{"INBOX/1"}, "x"); err == nil {
		t.Error("baseDir never set: want an error, got none")
	}
}

func TestIndexRejectsRelativeBaseDir(t *testing.T) {
	s := NewStore()
	t.Cleanup(func() { s.Close() })
	s.SetBaseDir("relative/path")
	if err := s.Index(Doc{Account: "acct", Mailbox: "INBOX", ID: "1"}); err == nil {
		t.Error("relative baseDir: want an error, got none")
	}
}

func TestIndexRejectsUnsafeAccountNames(t *testing.T) {
	s, _ := newTestStore(t)
	for _, account := range []string{"", ".", "..", "a/b", "a/..", "a\\b", "a\x00b"} {
		if err := s.Index(Doc{Account: account, Mailbox: "INBOX", ID: "1"}); err == nil {
			t.Errorf("account %q: want an error, got none", account)
		}
	}
}

func TestIndexAcceptsOrdinaryAccountNames(t *testing.T) {
	s, _ := newTestStore(t)
	for _, account := range []string{"work", "a.b", "a-b_c", "日本語"} {
		if err := s.Index(Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "hi"}); err != nil {
			t.Errorf("account %q: want no error, got %v", account, err)
		}
	}
}

// The actual bug this guards against: without openFailed, a second
// Vim's worth of searches against an account some other process is
// holding the index lock on would pay openTimeout's own wait on every
// single one of them -- these exercise the fast-fail/retry/
// clear-on-success state machine directly (a fake now, never an actual
// time.Sleep) rather than needing two real processes to fight over a
// real lock.
func TestIndexFailsFastWithinOpenFailureWindow(t *testing.T) {
	s, account := newTestStore(t)
	now := time.Now()
	s.now = func() time.Time { return now }
	remembered := errors.New("remembered failure")
	s.openFailed[account] = openFailure{err: remembered, until: now.Add(openFailureWindow)}

	_, _, err := s.acquire(account, false)
	if !errors.Is(err, remembered) {
		t.Errorf("within the window: want the remembered error, got %v", err)
	}
	if _, stillThere := s.openFailed[account]; !stillThere {
		t.Error("within the window: a failed fast-fail must not itself clear the memory")
	}
}

func TestIndexRetriesPastOpenFailureWindow(t *testing.T) {
	s, account := newTestStore(t)
	now := time.Now()
	s.now = func() time.Time { return now }
	s.openFailed[account] = openFailure{err: errors.New("stale failure"), until: now.Add(-time.Second)}
	// Reading never creates an index: there must be one to open.
	if err := create(indexDir(s.baseDir, account)); err != nil {
		t.Fatal(err)
	}

	if _, _, err := s.acquire(account, false); err != nil {
		t.Errorf("past the window: want a real retry to succeed, got %v", err)
	}
	if _, stillThere := s.openFailed[account]; stillThere {
		t.Error("past the window, and the retry succeeded: memory must be cleared")
	}
}

func TestIndexClearsFailureMemoryOnSuccess(t *testing.T) {
	s, account := newTestStore(t)
	// A real failure recorded by index() itself (not hand-built), via
	// SetBaseDir to a path validAccountDirName/filepath.IsAbs both
	// accept but bleve itself cannot open (a plain file where it
	// wants a directory).
	dir := t.TempDir()
	blocker := filepath.Join(dir, account, "bleve.index")
	if err := os.MkdirAll(filepath.Dir(blocker), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(blocker, []byte("not a bleve index"), 0o644); err != nil {
		t.Fatal(err)
	}
	s.SetBaseDir(dir)
	if _, _, err := s.acquire(account, false); err == nil {
		t.Fatal("opening a plain file as a bleve index: want an error, got none")
	}
	if _, ok := s.openFailed[account]; !ok {
		t.Fatal("that failure: want it remembered, got nothing")
	}

	// Fix it, and move {until} into the past so the next call actually
	// retries instead of just replaying the old memory.
	if err := os.Remove(blocker); err != nil {
		t.Fatal(err)
	}
	if err := create(blocker); err != nil {
		t.Fatal(err)
	}
	fail := s.openFailed[account]
	fail.until = time.Now().Add(-time.Second)
	s.openFailed[account] = fail

	if _, _, err := s.acquire(account, false); err != nil {
		t.Errorf("fixed and past the window: want success, got %v", err)
	}
	if _, stillThere := s.openFailed[account]; stillThere {
		t.Error("fixed and retried successfully: memory must be cleared")
	}
}

func TestSetBaseDirClearsAllFailureMemory(t *testing.T) {
	s, account := newTestStore(t)
	s.openFailed[account] = openFailure{err: errors.New("x"), until: time.Now().Add(time.Hour)}
	s.SetBaseDir(t.TempDir())
	if len(s.openFailed) != 0 {
		t.Errorf("SetBaseDir: want openFailed cleared, got %v", s.openFailed)
	}
}

// Reading an account nothing was indexed for neither fails nor creates
// an index: a message read, or a finder opened, in such an account must
// not make it one Accounts lists.
func TestReadingNeverCreatesAnIndex(t *testing.T) {
	s, account := newTestStore(t)
	if _, ok, err := s.SyncState(account, "INBOX"); err != nil || ok {
		t.Errorf("SyncState: ok %v, err %v", ok, err)
	}
	if res, err := s.MatchAccount(account, "x", 10); err != nil || len(res) != 0 {
		t.Errorf("MatchAccount: %v, %v", res, err)
	}
	if got, err := s.Missing(account, "INBOX", []string{"1", "2"}); err != nil || len(got) != 2 {
		t.Errorf("Missing: %v, %v", got, err)
	}
	if accounts, err := s.Accounts(); err != nil || len(accounts) != 0 {
		t.Errorf("Accounts: %v, %v", accounts, err)
	}
	if _, err := os.Stat(indexDir(s.baseDir, account)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("an index was created: %v", err)
	}
}

// Get reads a message back as indexed: every field, attachments split
// again, and nothing for a message never indexed.
func TestGetReadsBackWhatWasIndexed(t *testing.T) {
	s, account := newTestStore(t)
	d := Doc{Account: account, Mailbox: "INBOX", ID: "7", MessageID: "a@b",
		Subject: "Budget", From: "Alice <alice@example.com>", To: "bob@example.com",
		Cc: "Carol <carol@example.com>", Date: "Tue, 09 Apr 2013 12:30:50 +0900",
		Attachments: []string{"slides_v2.pdf", "notes.txt"}, Body: "the numbers"}
	mustIndex(t, s, d)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "8", Subject: "big", BodySkipped: true})

	got, ok, err := s.Get(account, "INBOX", "7")
	if err != nil || !ok {
		t.Fatalf("Get = %v, %v", ok, err)
	}
	if !reflect.DeepEqual(got, d) {
		t.Errorf("got  %+v\nwant %+v", got, d)
	}
	got, ok, err = s.Get(account, "INBOX", "8")
	if err != nil || !ok || !got.BodySkipped || got.Attachments != nil {
		t.Errorf("skipped body: %+v, %v, %v", got, ok, err)
	}
	if _, ok, err := s.Get(account, "INBOX", "9"); ok || err != nil {
		t.Errorf("never indexed: %v, %v", ok, err)
	}
	if _, ok, err := s.Get(account, "Archive", "7"); ok || err != nil {
		t.Errorf("same id, other mailbox: %v, %v", ok, err)
	}
	if _, ok, err := s.Get(account+"-none", "INBOX", "7"); ok || err != nil {
		t.Errorf("account with no index: %v, %v", ok, err)
	}
}
