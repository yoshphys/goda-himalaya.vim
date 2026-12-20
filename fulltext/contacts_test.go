package fulltext

import (
	"testing"
	"time"
)

// waitContacts asks Contacts until every book is read in.
func waitContacts(t *testing.T, s *Store, query string, sent func(string, string) bool) []Contact {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		got, complete := s.Contacts(query, 0, sent)
		if complete {
			return got
		}
		if time.Now().After(deadline) {
			t.Fatal("the address books were never read in")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// sentBox takes the mailbox named "Sent" for the only sent one.
func sentBox(_, mailbox string) bool { return mailbox == "Sent" }

// addresses is the address of each of cs, in order.
func addresses(cs []Contact) []string {
	var out []string
	for _, c := range cs {
		out = append(out, c.Address)
	}
	return out
}

// Who one wrote to ranks first, even below one who wrote more often (news
// scores 4 against bob's 3), one's own address is left out, and within
// each rank the more often named comes first.
func TestContactsRanksWrittenToFirst(t *testing.T) {
	s, account := newTestStore(t)
	s.now = func() time.Time { return time.Date(2026, 12, 20, 0, 0, 0, 0, time.UTC) }
	date := "Mon, 14 Dec 2026 10:00:00 +0000"
	for i, d := range []Doc{
		{Mailbox: "Sent", From: "Me <me@example.com>", To: "Bob <bob@example.com>"},
		{Mailbox: "INBOX", From: "News <news@example.com>", To: "me@example.com"},
		{Mailbox: "INBOX", From: "News <news@example.com>", To: "me@example.com"},
		{Mailbox: "INBOX", From: "News <news@example.com>", To: "me@example.com"},
		{Mailbox: "INBOX", From: "News <news@example.com>", To: "me@example.com"},
		{Mailbox: "INBOX", From: "Carol <carol@example.com>", To: "me@example.com"},
	} {
		d.Account, d.ID, d.Date = account, string(rune('1'+i)), date
		mustIndex(t, s, d)
	}
	got := addresses(waitContacts(t, s, "", sentBox))
	want := []string{"bob@example.com", "news@example.com", "carol@example.com"}
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
}

// A query matches the address or the name, case ignored, and the name
// kept is the latest one.
func TestContactsMatchesAddressOrName(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1",
		From: "Old Name <ALICE@example.com>", Date: "Mon, 14 Dec 2026 10:00:00 +0000"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2",
		From: "Alice Liddell <alice@example.com>", Date: "Tue, 15 Dec 2026 10:00:00 +0000"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "3", From: "bob@example.org"})
	got := waitContacts(t, s, "lidd", sentBox)
	if len(got) != 1 || got[0].Address != "alice@example.com" || got[0].Name != "Alice Liddell" || got[0].Seen != 2 {
		t.Fatalf("by name: %+v", got)
	}
	if got := addresses(waitContacts(t, s, "EXAMPLE.ORG", sentBox)); len(got) != 1 || got[0] != "bob@example.org" {
		t.Fatalf("by address: %v", got)
	}
}

// Mail indexed after the book was read in is counted too.
func TestContactsFollowsLaterIndexing(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", From: "a@example.com"})
	waitContacts(t, s, "", sentBox)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", From: "Zed <z@example.com>"})
	got := waitContacts(t, s, "zed", sentBox)
	if len(got) != 1 || got[0].Address != "z@example.com" {
		t.Fatalf("got %+v", got)
	}
}

func TestParseAddressesFallsBackToBareAddresses(t *testing.T) {
	got := parseAddresses(`Broken "quote <x@example.com>, y@example.com`)
	if len(got) != 2 || got[0].Address != "x@example.com" || got[1].Address != "y@example.com" {
		t.Fatalf("got %+v", got)
	}
}

// seen is how many times address is named, by what Contacts says once
// every book is read in; -1 when it is not there.
func seen(t *testing.T, s *Store, address string) int {
	t.Helper()
	for _, c := range waitContacts(t, s, "", sentBox) {
		if c.Address == address {
			return c.Seen
		}
	}
	return -1
}

// A message indexed while the book is being read in is counted once: by
// IndexBatch, not again when the build meets it in the index.
func TestContactsBuildSkipsWhatWasIndexedMeanwhile(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", From: "a@example.com"})
	b := s.startBook(account)
	if b == nil {
		t.Fatal("the account had a book already")
	}
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", From: "b@example.com"})
	s.buildBook(account, b)
	for _, address := range []string{"a@example.com", "b@example.com"} {
		if got := seen(t, s, address); got != 1 {
			t.Errorf("%s seen %d times, want 1", address, got)
		}
	}
	// Read in, the book keeps no list of documents any more.
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "3", From: "b@example.com"})
	if b.noted != nil {
		t.Errorf("a ready book still notes documents: %v", b.noted)
	}
}

// A build outlived by its book (SetBaseDir to another directory drops
// every book) leaves the account's new book alone.
func TestContactsStaleBuildLeavesTheNewBookAlone(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1", From: "a@example.com"})
	stale := s.startBook(account)
	s.dropContacts()
	fresh := s.startBook(account)
	if stale == nil || fresh == nil {
		t.Fatalf("books not made: %v, %v", stale, fresh)
	}
	s.buildBook(account, stale)
	s.contacts.mu.Lock()
	ready, counted, current := fresh.ready, len(fresh.tallies), s.contacts.books[account] == fresh
	s.contacts.mu.Unlock()
	if ready || counted != 0 || !current {
		t.Fatalf("the stale build touched the new book: ready %v, %d addresses, current %v", ready, counted, current)
	}
	s.buildBook(account, fresh)
	if got := seen(t, s, "a@example.com"); got != 1 {
		t.Errorf("seen %d times, want 1", got)
	}
}

// A name that only repeats the address does not replace a real one.
func TestContactsKeepsARealNameOverTheAddress(t *testing.T) {
	s, account := newTestStore(t)
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "1",
		From: "Alice Liddell <alice@example.com>", Date: "Mon, 14 Dec 2026 10:00:00 +0000"})
	mustIndex(t, s, Doc{Account: account, Mailbox: "INBOX", ID: "2", From: "bob@example.com",
		To: `"Alice@Example.com" <alice@example.com>`, Date: "Tue, 15 Dec 2026 10:00:00 +0000"})
	got := waitContacts(t, s, "alice", sentBox)
	if len(got) != 1 || got[0].Name != "Alice Liddell" {
		t.Fatalf("got %+v", got)
	}
}

// Decoded headers no parser takes as a list: each address is still found
// once, by its angle brackets when it has them, with the name before.
func TestParseAddressesOfOddDecodedText(t *testing.T) {
	for _, tc := range []struct {
		text string
		want []string // "name|address"
	}{
		// A decoded name with an "@" in it is not an address of its own.
		{`alice@work <a@example.com>`, []string{"alice@work|a@example.com"}},
		{`[ML] Bob <b@example.com>, c@example.com`, []string{"[ML] Bob|b@example.com", "|c@example.com"}},
		// The comma of a quoted name does not split it.
		{`"Doe, John" <j@example.com>, [x] Y <y@example.com>`,
			[]string{"Doe, John|j@example.com", "[x] Y|y@example.com"}},
		{`see 'q@example.com'.`, []string{"|q@example.com"}},
	} {
		var got []string
		for _, a := range parseAddresses(tc.text) {
			got = append(got, a.Name+"|"+a.Address)
		}
		if len(got) != len(tc.want) {
			t.Errorf("%s: got %q, want %q", tc.text, got, tc.want)
			continue
		}
		for i := range tc.want {
			if got[i] != tc.want[i] {
				t.Errorf("%s: got %q, want %q", tc.text, got, tc.want)
				break
			}
		}
	}
}
