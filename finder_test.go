package main

import (
	"strings"
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

func newFinderTestStore(t *testing.T) (*fulltext.Store, string) {
	t.Helper()
	account := "himalaya-finder-go-test-" + t.Name()
	s := fulltext.NewStore()
	// t.TempDir(), not os.UserCacheDir(): SetBaseDir() being skipped
	// here previously left baseDir at its own zero value (""), which
	// indexDir() then joined into a path relative to the process's own
	// current directory (wherever `go test` happened to be run from) --
	// scattering a himalaya-finder-go-test-Test*/bleve.index per test
	// across the repository root instead of a throwaway temp dir.
	s.SetBaseDir(t.TempDir())
	t.Cleanup(func() {
		if err := s.Close(); err != nil {
			t.Error(err)
		}
	})
	return s, account
}

func env(account, mailbox, id, subject, sender string) UnifiedEnvelope {
	return UnifiedEnvelope{
		Envelope: himalayacli.Envelope{ID: id, Subject: subject, Sender: sender, Flags: []string{"seen"}},
		Account:  account,
		Mailbox:  mailbox,
	}
}

func TestFindMatchesEmptyQueryReturnsAllUnranked(t *testing.T) {
	store, account := newFinderTestStore(t)
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "a", "x"), env(account, "INBOX", "2", "b", "y")}
	got, _ := findMatches(envelopes, "", false, store)
	if len(got) != 2 || got[0].ID != "1" || got[1].ID != "2" {
		t.Errorf("got %+v", got)
	}
}

func TestFindMatchesSubjectFuzzy(t *testing.T) {
	store, account := newFinderTestStore(t)
	envelopes := []UnifiedEnvelope{
		env(account, "INBOX", "1", "Reminder of Group Meeting", "watanabe"),
		env(account, "INBOX", "2", "Totally unrelated", "someone"),
	}
	got, _ := findMatches(envelopes, "meeting", false, store)
	if len(got) != 1 || got[0].ID != "1" {
		t.Errorf("got %+v", got)
	}
}

func TestFindMatchesLocalModeIncludesBodyMatchFromLoadedList(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "let's discuss the budget"})
	envelopes := []UnifiedEnvelope{
		env(account, "INBOX", "1", "no useful subject", "watanabe"),
		env(account, "INBOX", "2", "also nothing useful", "someone"),
	}
	got, _ := findMatches(envelopes, "budget", false, store)
	if len(got) != 1 || got[0].ID != "1" {
		t.Errorf("got %+v", got)
	}
}

func TestFindMatchesLocalModeNeverAddsRowsNotAlreadyGiven(t *testing.T) {
	store, account := newFinderTestStore(t)
	// Indexed, but not part of the given envelopes at all.
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "99", Body: "budget talk"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "unrelated", "x")}
	got, _ := findMatches(envelopes, "budget", false, store)
	if len(got) != 0 {
		t.Errorf("local mode must not introduce new rows, got %+v", got)
	}
}

func TestFindMatchesGlobalModeAddsRowsNotInList(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "99", Subject: "old budget thread", From: "boss@example.com", Date: "2026-01-01", Body: "budget talk"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "unrelated", "x")}

	got, _ := findMatches(envelopes, "budget", true, store)
	if len(got) != 1 || got[0].ID != "99" {
		t.Fatalf("got %+v", got)
	}
	if got[0].Flags != nil {
		t.Errorf("a synthesized global hit's Flags should be nil (unknown), got %v", got[0].Flags)
	}
	if got[0].Subject != "old budget thread" {
		t.Errorf("got subject %q", got[0].Subject)
	}
}

// Global mode searches every indexed mailbox of every account, whatever
// the list it was opened from holds, newest first, one row per message
// however many mailboxes it is filed in.
func TestFindMatchesGlobalModeReachesEveryIndexedMailbox(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "Archive", ID: "99", Body: "budget talk", Date: "2026-01-01T00:00:00Z"})
	mustIndex(t, store, fulltext.Doc{Account: "other", Mailbox: "INBOX", ID: "5", Body: "budget plan", Date: "2026-03-01T00:00:00Z"})
	// The same message under two labels.
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "Work", ID: "7", MessageID: "<m@x>", Body: "budget memo", Date: "2026-02-01T00:00:00Z"})
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "Later", ID: "8", MessageID: "<m@x>", Body: "budget memo", Date: "2026-02-01T00:00:00Z"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "unrelated", "x")}

	got, indexErr := findMatches(envelopes, "budget", true, store)
	if indexErr != "" {
		t.Fatal(indexErr)
	}
	var keys []string
	for _, e := range got {
		keys = append(keys, e.Account+"/"+e.Mailbox)
	}
	if len(got) != 3 || keys[0] != "other/INBOX" || keys[2] != account+"/Archive" {
		t.Errorf("got %v, want other/INBOX, then the memo once, then Archive", keys)
	}
	if got[0].Flags != nil {
		t.Errorf("a row from the index claims to know its flags: %v", got[0].Flags)
	}
	if !strings.HasPrefix(got[0].Date, "2026-03-01") {
		t.Errorf("date %q, want RFC 3339", got[0].Date)
	}
}

func TestFindMatchesDedupesAcrossFuzzyAndBodyMatch(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "budget budget budget"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "budget", "x")}

	got, _ := findMatches(envelopes, "budget", true, store)
	if len(got) != 1 {
		t.Errorf("matched by both subject and body: should appear once, got %+v", got)
	}
}

func TestFindMatchesHighlightsSubjectMatch(t *testing.T) {
	store, account := newFinderTestStore(t)
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "Budget report", "alice")}
	got, _ := findMatches(envelopes, "Budget", false, store)
	if len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
	if len(got[0].SubjectMatch) == 0 {
		t.Errorf("expected subject match positions, got none")
	}
	if len(got[0].SenderMatch) != 0 {
		t.Errorf("expected no sender match, got %v", got[0].SenderMatch)
	}
	if got[0].SubjectMatch[0] != 0 {
		t.Errorf("expected first match at byte 0 of subject, got %v", got[0].SubjectMatch)
	}
}

func TestFindMatchesHighlightsSenderMatch(t *testing.T) {
	store, account := newFinderTestStore(t)
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "unrelated subject", "watanabe")}
	got, _ := findMatches(envelopes, "watanabe", false, store)
	if len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
	if len(got[0].SenderMatch) == 0 {
		t.Errorf("expected sender match positions, got none")
	}
	if len(got[0].SubjectMatch) != 0 {
		t.Errorf("expected no subject match, got %v", got[0].SubjectMatch)
	}
	if got[0].SenderMatch[0] != 0 {
		t.Errorf("expected first match at byte 0 of sender, got %v", got[0].SenderMatch)
	}
}

func TestFindMatchesBodyOnlyMatchHasNoHighlight(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "let's discuss the budget"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "no useful subject", "watanabe")}
	got, _ := findMatches(envelopes, "budget", false, store)
	if len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
	if got[0].SubjectMatch != nil || got[0].SenderMatch != nil {
		t.Errorf("a body-only match should carry no subject/sender highlight, got subj=%v sender=%v",
			got[0].SubjectMatch, got[0].SenderMatch)
	}
}

func TestFindMatchesEmptyQueryHasNoHighlight(t *testing.T) {
	store, account := newFinderTestStore(t)
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "a", "x")}
	got, _ := findMatches(envelopes, "", false, store)
	if len(got) != 1 || got[0].SubjectMatch != nil || got[0].SenderMatch != nil {
		t.Errorf("got %+v", got)
	}
}

// The actual bug this guards against: findMatches silently
// swallowing a full-text index error left no way for a caller (the
// finder UI) to tell "no body matches" apart from "body search did
// not even run" -- this checks the second return value actually
// carries it, and that subject/sender results (which never touch the
// index at all) still come back regardless.
func TestFindMatchesReturnsIndexErrorWithoutLosingSubjectMatches(t *testing.T) {
	store, account := newFinderTestStore(t)
	// SetBaseDir("") forces every store.MatchDocs/MatchBodyInMailbox
	// call below to fail outright (see fulltext.Store's own doc
	// comment on index()) -- a real index error, not a hand-built one.
	store.SetBaseDir("")
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "Budget report", "alice")}

	got, indexErr := findMatches(envelopes, "Budget", true, store)
	if indexErr == "" {
		t.Error("index unreachable: want a non-empty indexErr, got none")
	}
	if len(got) != 1 || got[0].ID != "1" {
		t.Errorf("subject/sender matching never touches the index: want the match kept, got %+v", got)
	}
}

func mustIndex(t *testing.T, s *fulltext.Store, d fulltext.Doc) {
	t.Helper()
	if err := s.Index(d); err != nil {
		t.Fatal(err)
	}
}

// A message already shown (here matched by subject in the list the
// finder was opened on) is not shown again from another mailbox it is
// filed in.
func TestFindMatchesGlobalDedupesAgainstShownRows(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "1", MessageID: "<m@x>", Subject: "Budget report", Body: "numbers", Date: "2026-02-01T00:00:00Z"})
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "All Mail", ID: "9", MessageID: "<m@x>", Subject: "Budget report", Body: "numbers", Date: "2026-02-01T00:00:00Z"})
	envelopes := []UnifiedEnvelope{env(account, "INBOX", "1", "Budget report", "alice")}

	got, _ := findMatches(envelopes, "Budget", true, store)
	if len(got) != 1 || got[0].Mailbox != "INBOX" {
		t.Errorf("got %+v, want the INBOX row alone", got)
	}
}

// Undated hits come after dated ones, across accounts too.
func TestFindMatchesGlobalPutsUndatedLast(t *testing.T) {
	store, account := newFinderTestStore(t)
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "budget", Date: "garbage"})
	mustIndex(t, store, fulltext.Doc{Account: "other", Mailbox: "INBOX", ID: "2", Body: "budget", Date: "2020-01-01T00:00:00Z"})
	mustIndex(t, store, fulltext.Doc{Account: account, Mailbox: "INBOX", ID: "3", Body: "budget", Date: "2026-01-01T00:00:00Z"})

	got, _ := findMatches(nil, "budget", true, store)
	var ids []string
	for _, e := range got {
		ids = append(ids, e.ID)
	}
	if strings.Join(ids, " ") != "3 2 1" {
		t.Errorf("order %v, want 3 2 1", ids)
	}
}
