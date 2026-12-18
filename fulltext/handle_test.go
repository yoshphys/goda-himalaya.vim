package fulltext

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

// newSharedStores returns two Stores over one base directory: two Vims'
// copies of this plugin, as far as the index's file lock can tell (a
// bbolt lock belongs to the open file, so two in one process conflict
// just as two processes do).
func newSharedStores(t *testing.T, idle time.Duration) (*Store, *Store) {
	t.Helper()
	base := t.TempDir()
	mk := func() *Store {
		s := NewStore()
		s.SetBaseDir(base)
		s.idleRead, s.idleWrite = idle, idle
		t.Cleanup(func() { s.Close() })
		return s
	}
	return mk(), mk()
}

func waitClosed(t *testing.T, s *Store, account string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if open, _ := s.isOpen(account); !open {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("the index was never closed while idle")
}

func TestIndexClosesWhenIdle(t *testing.T) {
	a, _ := newSharedStores(t, 50*time.Millisecond)
	mustIndex(t, a, Doc{Account: "acct", Mailbox: "INBOX", ID: "1", Body: "hello"})
	if open, writable := a.isOpen("acct"); !open || !writable {
		t.Fatalf("right after a write: open %v, writable %v; want both", open, writable)
	}
	waitClosed(t, a, "acct")
}

func TestReadsShareAndWriteWaitsForThem(t *testing.T) {
	a, b := newSharedStores(t, 50*time.Millisecond)
	mustIndex(t, a, Doc{Account: "acct", Mailbox: "INBOX", ID: "1", Body: "hello"})
	waitClosed(t, a, "acct")

	// Two readers at once: both get in.
	ia, relA, err := a.acquire("acct", false)
	if err != nil {
		t.Fatal(err)
	}
	if _, relB, err := b.acquire("acct", false); err != nil {
		t.Fatalf("a second reader: %v", err)
	} else {
		relB()
	}
	_ = ia

	// A writer elsewhere waits for the reader to let go, then writes.
	done := make(chan error, 1)
	go func() {
		done <- b.Index(Doc{Account: "acct", Mailbox: "INBOX", ID: "2", Body: "world"})
	}()
	select {
	case err := <-done:
		t.Fatalf("the write went in under a reader: %v", err)
	case <-time.After(300 * time.Millisecond):
	}
	relA()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("the write, once the reader was idle: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the write never went in")
	}
	waitClosed(t, b, "acct")
	if has, err := a.Has("acct", "INBOX", "2"); err != nil || !has {
		t.Errorf("the other store does not see the write (has %v, err %v)", has, err)
	}
}

func TestReadFailsFastWhileAnotherWrites(t *testing.T) {
	a, b := newSharedStores(t, time.Hour)
	_, release, err := a.acquire("acct", true)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	start := time.Now()
	_, err = b.MatchDocs("acct", []string{"INBOX/1"}, "x")
	if err == nil || !strings.Contains(err.Error(), "another process") {
		t.Fatalf("want an 'another process' error, got %v", err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("the failed read took %v", took)
	}
	// Remembered: the next one does not wait again.
	start = time.Now()
	if _, err := b.MatchDocs("acct", []string{"INBOX/1"}, "x"); err == nil {
		t.Fatal("want the remembered error")
	}
	if took := time.Since(start); took > 100*time.Millisecond {
		t.Errorf("the remembered failure still waited %v", took)
	}
}

func TestSameStoreUpgradesReadToWrite(t *testing.T) {
	a, _ := newSharedStores(t, time.Hour)
	mustIndex(t, a, Doc{Account: "acct", Mailbox: "INBOX", ID: "1", Body: "x"})
	a.Close()
	if _, err := a.Has("acct", "INBOX", "1"); err != nil {
		t.Fatal(err)
	}
	if _, writable := a.isOpen("acct"); writable {
		t.Fatal("a read opened the index for writing")
	}
	mustIndex(t, a, Doc{Account: "acct", Mailbox: "INBOX", ID: "2", Body: "y"})
	if _, writable := a.isOpen("acct"); !writable {
		t.Error("a write did not reopen the index for writing")
	}
}

func TestMissingAndBatch(t *testing.T) {
	s, account := newTestStore(t)
	var docs []Doc
	for i := range 5 {
		docs = append(docs, Doc{Account: account, Mailbox: "INBOX", ID: fmt.Sprint(i), Body: "batch"})
	}
	if err := s.IndexBatch(account, docs[:3]); err != nil {
		t.Fatal(err)
	}
	missing, err := s.Missing(account, "INBOX", []string{"0", "1", "2", "3", "4"})
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(missing) != "[3 4]" {
		t.Errorf("missing %v, want [3 4]", missing)
	}
	if err := s.IndexBatch(account, []Doc{{Account: "other", Mailbox: "INBOX", ID: "9"}}); err == nil {
		t.Error("a document of another account in the batch: want an error")
	}
}

func TestSyncStateIDsAndDeleteMailbox(t *testing.T) {
	s, account := newTestStore(t)
	if _, ok, err := s.SyncState(account, "INBOX"); err != nil || ok {
		t.Fatalf("fresh: ok %v, err %v", ok, err)
	}
	want := SyncState{UIDValidity: 7, High: 1200, Low: 3, Done: true, Failed: []string{"42"}}
	if err := s.SetSyncState(account, "INBOX", want); err != nil {
		t.Fatal(err)
	}
	got, ok, err := s.SyncState(account, "INBOX")
	if err != nil || !ok || fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("got %+v (ok %v, err %v), want %+v", got, ok, err, want)
	}

	var docs []Doc
	for i := range 2500 {
		docs = append(docs, Doc{Account: account, Mailbox: "INBOX", ID: fmt.Sprint(i), Body: "x"})
	}
	docs = append(docs, Doc{Account: account, Mailbox: "INBOX/Archive", ID: "1", Body: "x"})
	if err := s.IndexBatch(account, docs); err != nil {
		t.Fatal(err)
	}
	ids, err := s.IDs(account, "INBOX")
	if err != nil || len(ids) != 2500 {
		t.Fatalf("IDs: %d ids (err %v), want 2500", len(ids), err)
	}
	if err := s.DeleteIDs(account, "INBOX", []string{"0", "1"}); err != nil {
		t.Fatal(err)
	}
	if ids, _ := s.IDs(account, "INBOX"); len(ids) != 2498 {
		t.Errorf("after DeleteIDs: %d, want 2498", len(ids))
	}
	if err := s.DeleteMailbox(account, "INBOX"); err != nil {
		t.Fatal(err)
	}
	if ids, _ := s.IDs(account, "INBOX"); len(ids) != 0 {
		t.Errorf("after DeleteMailbox: %d ids left", len(ids))
	}
	if _, ok, _ := s.SyncState(account, "INBOX"); ok {
		t.Error("DeleteMailbox left the sync state")
	}
	if ids, _ := s.IDs(account, "INBOX/Archive"); len(ids) != 1 {
		t.Errorf("another mailbox lost its message: %v", ids)
	}
}

func TestCoverage(t *testing.T) {
	s, account := newTestStore(t)
	if c, err := s.Coverage(); err != nil || len(c) != 0 {
		t.Fatalf("nothing indexed: %+v, %v", c, err)
	}
	docs := []Doc{
		{Account: account, Mailbox: "INBOX", ID: "1", Body: "x", Date: "2024-03-02T10:00:00Z"},
		{Account: account, Mailbox: "INBOX", ID: "2", Body: "x", Date: "2026-12-01T10:00:00Z"},
		{Account: account, Mailbox: "Sent", ID: "3", Body: "x", Date: "2025-01-01T10:00:00Z"},
		// Indexed, but never synced: not a mailbox the index keeps.
		{Account: account, Mailbox: "Other", ID: "4", Body: "x"},
	}
	if err := s.IndexBatch(account, docs); err != nil {
		t.Fatal(err)
	}
	s.SetSyncState(account, "INBOX", SyncState{UIDValidity: 1, Done: false})
	s.SetSyncState(account, "Sent", SyncState{UIDValidity: 1, Done: true})

	c, err := s.Coverage()
	if err != nil {
		t.Fatal(err)
	}
	if len(c) != 2 || c[0].Mailbox != "INBOX" || c[1].Mailbox != "Sent" {
		t.Fatalf("coverage %+v", c)
	}
	if c[0].Count != 2 || c[0].Done || !strings.HasPrefix(c[0].Oldest, "2024-03-02") || !strings.HasPrefix(c[0].Newest, "2026-12-01") {
		t.Errorf("INBOX %+v", c[0])
	}
	if c[1].Count != 1 || !c[1].Done {
		t.Errorf("Sent %+v", c[1])
	}
	if err := s.DeleteMailbox(account, "Sent"); err != nil {
		t.Fatal(err)
	}
	if c, _ := s.Coverage(); len(c) != 1 {
		t.Errorf("after DeleteMailbox: %+v", c)
	}
}
