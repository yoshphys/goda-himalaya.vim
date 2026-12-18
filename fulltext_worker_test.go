package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// newIndexingClient is a himalaya that answers `envelope list` from
// pages ("<page>.json") and `message read ID --raw --json` from
// "<ID>.eml" (failing for an id with no file), and logs every message
// read to "reads.log".
func newIndexingClient(t *testing.T, pages map[string]string, messages map[string]string) (himalayacli.Client, func() []string) {
	t.Helper()
	dir := t.TempDir()
	for name, body := range pages {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for id, raw := range messages {
		wire, _ := json.Marshal(map[string]string{"message": raw})
		if err := os.WriteFile(filepath.Join(dir, id+".eml"), wire, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	script := filepath.Join(dir, "fake-himalaya.sh")
	body := `#!/bin/sh
d="` + dir + `"
if [ "$1" = message ]; then
  echo "$3" >> "$d/reads.log"
  if [ -f "$d/$3.eml" ]; then cat "$d/$3.eml"; exit 0; fi
  echo '{"error":"no such message"}'; exit 1
fi
page=1
while [ $# -gt 0 ]; do
  case "$1" in
    --page=*) page=${1#--page=}; shift ;;
    --page) page=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ -f "$d/$page.json" ]; then cat "$d/$page.json"; else echo '{"envelopes":[]}'; fi
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	reads := func() []string {
		b, _ := os.ReadFile(filepath.Join(dir, "reads.log"))
		return strings.Fields(string(b))
	}
	return himalayacli.Client{Bin: script}, reads
}

func TestIndexMailboxBatchesAndSkipsIndexed(t *testing.T) {
	msg := func(subject, body string) string {
		return "From: 山田 <yamada@example.com>\r\nTo: me@example.com\r\nSubject: " + subject +
			"\r\nMessage-ID: <" + subject + "@x>\r\n\r\n" + body + "\r\n"
	}
	client, reads := newIndexingClient(t,
		map[string]string{"1": `{"envelopes":[` + walkEnv("3", "2026-01-03T00:00:00Z") + `,` +
			walkEnv("2", "2026-01-02T00:00:00Z") + `,` + walkEnv("1", "2026-01-01T00:00:00Z") + `]}`},
		map[string]string{"3": msg("c", "会議室の予約"), "1": msg("a", "old news")})
	store := fulltext.NewStore()
	store.SetBaseDir(t.TempDir())
	t.Cleanup(func() { store.Close() })
	if err := store.Index(fulltext.Doc{Account: "acct", Mailbox: "INBOX", ID: "1", Body: "already"}); err != nil {
		t.Fatal(err)
	}

	if !store.TryStart("acct", "INBOX") {
		t.Fatal("TryStart")
	}
	indexMailboxByRead(context.Background(), client, store, "acct", "INBOX")

	if got := reads(); strings.Join(got, ",") != "3,2" {
		t.Errorf("read %v, want 3 and 2 (1 is indexed already)", got)
	}
	st := store.GetStatus("acct", "INBOX")
	if st.Running || st.Error != "" || st.Indexed != 1 {
		t.Errorf("status %+v, want 1 indexed (2 fails to read), not running, no error", st)
	}
	hits, err := store.MatchBodyInMailbox("acct", "INBOX", "会議室", 10)
	if err != nil || len(hits) != 1 || hits[0].ID != "3" {
		t.Errorf("searching the indexed body: %+v (err %v)", hits, err)
	}
	hits, err = store.MatchBodyInMailbox("acct", "INBOX", "yamada", 10)
	if err != nil || len(hits) != 1 {
		t.Errorf("searching the From header: %+v (err %v)", hits, err)
	}
}

func TestIndexQueueOnlyIntoSyncedMailboxes(t *testing.T) {
	store := fulltext.NewStore()
	store.SetBaseDir(t.TempDir())
	t.Cleanup(func() { store.Close() })
	if err := store.SetSyncState("acct", "INBOX", fulltext.SyncState{UIDValidity: 1}); err != nil {
		t.Fatal(err)
	}
	q := newIndexQueue(store)
	raw := "Subject: x\r\nMessage-ID: <x@y>\r\n\r\nquantum chromodynamics\r\n"
	q.add("acct", "INBOX", "7", raw)
	q.add("acct", "Archive", "8", raw)
	q.flush()
	if has, _ := store.Has("acct", "INBOX", "7"); !has {
		t.Error("a message read in a synced mailbox was not indexed")
	}
	if has, _ := store.Has("acct", "Archive", "8"); has {
		t.Error("a message read in a mailbox never indexed was indexed")
	}
}

// Deleting or moving mail in an account nothing was indexed for leaves
// it without an index.
func TestDeleteAndMoveCreateNoIndex(t *testing.T) {
	s := fulltext.NewStore()
	s.SetBaseDir(t.TempDir())
	t.Cleanup(func() { s.Close() })
	if err := s.Delete("acct", "INBOX", "1"); err != nil {
		t.Fatal(err)
	}
	client := himalayacli.Client{Bin: "/nonexistent/himalaya"}
	reindexMoved(context.Background(), client, s, "acct", "INBOX", "Archive", []string{"1", "2"})
	if accounts, err := s.Accounts(); err != nil || len(accounts) != 0 {
		t.Errorf("accounts %v, %v", accounts, err)
	}
}
