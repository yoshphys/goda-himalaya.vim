package fulltext

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/blevesearch/bleve/v2"
)

// hitIDs runs MatchBodyInMailbox over INBOX and returns the ids found.
func hitIDs(t *testing.T, s *Store, account, query string) []string {
	t.Helper()
	hits, err := s.MatchBodyInMailbox(account, "INBOX", query, 50)
	if err != nil {
		t.Fatal(err)
	}
	ids := make([]string, 0, len(hits))
	for _, h := range hits {
		ids = append(ids, h.ID)
	}
	return ids
}

func expectHits(t *testing.T, s *Store, account, query string, want ...string) {
	t.Helper()
	got := hitIDs(t, s, account, query)
	if fmt.Sprint(sortedCopy(got)) != fmt.Sprint(sortedCopy(want)) {
		t.Errorf("query %q: got %v, want %v", query, got, want)
	}
}

func sortedCopy(xs []string) []string {
	out := append([]string(nil), xs...)
	for i := range out {
		for j := i + 1; j < len(out); j++ {
			if out[j] < out[i] {
				out[i], out[j] = out[j], out[i]
			}
		}
	}
	return out
}

func TestJapaneseBodyMatchesAnyTwoCharacters(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "来週の会議室の予約についてお知らせします"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "ランチの予約をしました"})

	expectHits(t, s, account, "会議室", "1")
	expectHits(t, s, account, "会議", "1")
	expectHits(t, s, account, "議室", "1")
	expectHits(t, s, account, "予約", "1", "2")
	expectHits(t, s, account, "予約 会議", "1")
	expectHits(t, s, account, "予約 lunch")
	// Katakana, and its half-width form folded to it.
	expectHits(t, s, account, "ランチ", "2")
	expectHits(t, s, account, "ﾗﾝﾁ", "2")
}

func TestJapaneseWordMustMatchInOrder(t *testing.T) {
	s, account := newTestStore(t)
	// 会議 and 議室 both occur, but never as 会議室.
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "会議 と 議室"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "大会議室"})

	expectHits(t, s, account, "会議室", "2")
}

func TestLoneCJKCharacterAddsNoCondition(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "会議の資料"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "budget report"})

	expectHits(t, s, account, "会")
	expectHits(t, s, account, "資料 会", "1")
	expectHits(t, s, account, "budget 会", "2")
}

func TestMixedScriptWord(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "明日のZoom会議のURLです"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "Zoomの使い方と会議の進め方"})

	expectHits(t, s, account, "Zoom会議", "1")
	expectHits(t, s, account, "Zoom 会議", "1", "2")
	expectHits(t, s, account, "ＺＯＯＭ", "1", "2")
	expectHits(t, s, account, "会議 zo", "1", "2")
}

func TestHeaderFieldsAndAttachmentsAreSearched(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1",
		From: "山田 太郎 <yamada@example.com>", To: "Hanako <hanako@example.org>",
		Cc: "lab-members@example.ac.jp", Subject: "研究会のお知らせ",
		Attachments: []string{"slides_v2.pdf", "hadron-2026.tex"}, Body: "see attached"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "nothing to see"})

	for _, q := range []string{"太郎", "yamada", "hanako", "lab", "研究会", "slides", "v2 pdf", "slid", "hadron 2026"} {
		expectHits(t, s, account, q, "1")
	}
}

func TestMatchBodyInMailboxIsExactAndNotCrowdedOut(t *testing.T) {
	s, account := newTestStore(t)
	for i := range 30 {
		mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX/Archive", ID: fmt.Sprint(100 + i), Body: "budget budget budget"})
	}
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "budget"})

	hits, err := s.MatchBodyInMailbox(account, "INBOX", "budget", 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(hits) != 1 || hits[0].ID != "1" || hits[0].Mailbox != "INBOX" {
		t.Errorf("got %+v, want only INBOX/1", hits)
	}
}

func TestOutdatedIndexIsRebuilt(t *testing.T) {
	base := t.TempDir()
	account := "acct"
	path := indexDir(base, account)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	old, err := bleve.New(path, bleve.NewIndexMapping())
	if err != nil {
		t.Fatal(err)
	}
	if err := old.Index("INBOX/1", map[string]any{"body": "stale"}); err != nil {
		t.Fatal(err)
	}
	old.Close()

	s := NewStore()
	s.SetBaseDir(base)
	defer s.Close()
	has, err := s.Has(account, "INBOX", "1")
	if err != nil {
		t.Fatal(err)
	}
	if has {
		t.Error("a document from the outdated index survived")
	}
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", Body: "会議"})
	expectHits(t, s, account, "会議", "2")
	s.Close()

	// Reopened: the stamp is there, so nothing is thrown away again.
	s2 := NewStore()
	s2.SetBaseDir(base)
	defer s2.Close()
	if has, err := s2.Has(account, "INBOX", "2"); err != nil || !has {
		t.Errorf("reopening a current index lost its document (has %v, err %v)", has, err)
	}
}

func TestIndexDirectoryIsPrivate(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", Body: "x"})
	info, err := os.Stat(filepath.Dir(indexDir(s.baseDir, account)))
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm != 0o700 {
		t.Errorf("account directory mode %o, want 700", perm)
	}
}

func TestParseDate(t *testing.T) {
	want := time.Date(2026, 12, 18, 3, 17, 0, 0, time.UTC)
	for _, s := range []string{"2026-12-18T12:17:00+09:00", "Fri, 18 Dec 2026 12:17:00 +0900", "Fri, 18 Dec 2026 12:17:00 +0900 (JST)"} {
		if got := parseDate(s); !got.Equal(want) {
			t.Errorf("parseDate(%q) = %v, want %v", s, got, want)
		}
	}
	if got := parseDate("not a date"); !got.IsZero() {
		t.Errorf("parseDate(garbage) = %v, want zero", got)
	}
}

func TestTruncateUTF8KeepsWholeCharacters(t *testing.T) {
	if got := truncateUTF8("会議室", 7); got != "会議" {
		t.Errorf("got %q, want 会議", got)
	}
	if got := truncateUTF8("abc", 10); got != "abc" {
		t.Errorf("got %q", got)
	}
}
