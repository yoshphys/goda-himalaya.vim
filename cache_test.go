package main

import (
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// pageSize is now part of cacheKey (see cache.go's own doc comment on
// cacheKey): two page_size settings for the same (account, mailbox,
// page) must not collide, each getting its own slot.
func TestCacheGetSetKeyedByPageSize(t *testing.T) {
	c := newCache()
	gen := c.generation("acct", "INBOX")
	small := []himalayacli.Envelope{{ID: "1"}}
	big := []himalayacli.Envelope{{ID: "1"}, {ID: "2"}, {ID: "3"}}
	c.set("acct", "INBOX", 1, 1, small, gen)
	c.set("acct", "INBOX", 1, 3, big, gen)

	gotSmall, ok := c.get("acct", "INBOX", 1, 1)
	if !ok || len(gotSmall) != 1 {
		t.Fatalf("page_size=1: got %v, ok=%v", gotSmall, ok)
	}
	gotBig, ok := c.get("acct", "INBOX", 1, 3)
	if !ok || len(gotBig) != 3 {
		t.Fatalf("page_size=3: got %v, ok=%v", gotBig, ok)
	}
	if _, ok := c.get("acct", "INBOX", 1, 0); ok {
		t.Errorf("page_size=0 (never set) should miss, not fall back to another page_size's entry")
	}
}

// invalidate still drops every page_size variant of (account, mailbox):
// it only ever matched on k.account/k.mailbox (see cache.go), so adding
// pageSize to cacheKey must not have narrowed that match.
func TestCacheInvalidateDropsEveryPageSizeVariant(t *testing.T) {
	c := newCache()
	gen := c.generation("acct", "INBOX")
	c.set("acct", "INBOX", 1, 0, []himalayacli.Envelope{{ID: "1"}}, gen)
	c.set("acct", "INBOX", 1, 50, []himalayacli.Envelope{{ID: "1"}}, gen)

	c.invalidate("acct", "INBOX")

	if _, ok := c.get("acct", "INBOX", 1, 0); ok {
		t.Errorf("page_size=0 entry survived invalidate")
	}
	if _, ok := c.get("acct", "INBOX", 1, 50); ok {
		t.Errorf("page_size=50 entry survived invalidate")
	}
}

// A late set() from a fetch started before invalidate (lower gen) must
// still lose regardless of page_size (see cache.go's own doc comment on
// generation/set) -- the pageSize addition to cacheKey must not have
// bypassed that staleness check, which compares gen, never cacheKey.
func TestCacheSetRejectsStaleGenerationRegardlessOfPageSize(t *testing.T) {
	c := newCache()
	staleGen := c.generation("acct", "INBOX")
	c.invalidate("acct", "INBOX") // bumps the real generation past staleGen

	c.set("acct", "INBOX", 1, 50, []himalayacli.Envelope{{ID: "late"}}, staleGen)

	if _, ok := c.get("acct", "INBOX", 1, 50); ok {
		t.Errorf("a set() under a stale generation must be dropped, not cached")
	}
}

func TestBodyCacheGetMiss(t *testing.T) {
	c := newBodyCache()
	if _, ok := c.get("acct", "INBOX", "1"); ok {
		t.Errorf("fresh cache must miss")
	}
}

func TestBodyCacheSetThenGetHits(t *testing.T) {
	c := newBodyCache()
	c.set("acct", "INBOX", "1", "raw bytes")
	got, ok := c.get("acct", "INBOX", "1")
	if !ok || got != "raw bytes" {
		t.Fatalf("got %q, ok=%v, want %q, ok=true", got, ok, "raw bytes")
	}
}

// Same {id}, different {account}/{mailbox}: an IMAP UID is only unique
// within its own mailbox (cache.go's own bodyCache doc comment), so
// these must be three independent entries, never colliding.
func TestBodyCacheKeyedByAccountAndMailboxToo(t *testing.T) {
	c := newBodyCache()
	c.set("acct-a", "INBOX", "1", "a-inbox")
	c.set("acct-a", "Trash", "1", "a-trash")
	c.set("acct-b", "INBOX", "1", "b-inbox")

	for _, tc := range []struct{ account, mailbox, want string }{
		{"acct-a", "INBOX", "a-inbox"},
		{"acct-a", "Trash", "a-trash"},
		{"acct-b", "INBOX", "b-inbox"},
	} {
		got, ok := c.get(tc.account, tc.mailbox, "1")
		if !ok || got != tc.want {
			t.Errorf("(%s, %s): got %q, ok=%v, want %q", tc.account, tc.mailbox, got, ok, tc.want)
		}
	}
}

// set() on an already-present key overwrites in place, without
// evicting anything else.
func TestBodyCacheSetOverwritesExistingKeyInPlace(t *testing.T) {
	c := newBodyCache()
	c.set("acct", "INBOX", "1", "first")
	c.set("acct", "INBOX", "2", "second")
	c.set("acct", "INBOX", "1", "first-updated")

	got1, ok1 := c.get("acct", "INBOX", "1")
	got2, ok2 := c.get("acct", "INBOX", "2")
	if !ok1 || got1 != "first-updated" {
		t.Errorf("id 1: got %q, ok=%v, want %q, ok=true", got1, ok1, "first-updated")
	}
	if !ok2 || got2 != "second" {
		t.Errorf("id 2 must survive overwriting id 1: got %q, ok=%v", got2, ok2)
	}
}

// Past bodyCacheCap, the single OLDEST entry (by insertion order, not
// by last access -- see bodyCache's own doc comment: plain FIFO, no
// real LRU) is evicted to make room for each new one.
func TestBodyCacheEvictsOldestPastCap(t *testing.T) {
	c := newBodyCache()
	for i := 0; i < bodyCacheCap; i++ {
		c.set("acct", "INBOX", string(rune('a'+i)), "body")
	}
	if _, ok := c.get("acct", "INBOX", "a"); !ok {
		t.Fatalf("setup: the very first entry must still be there, exactly at cap")
	}
	c.set("acct", "INBOX", "one-more", "body")

	if _, ok := c.get("acct", "INBOX", "a"); ok {
		t.Errorf("the oldest entry must have been evicted once past cap")
	}
	if _, ok := c.get("acct", "INBOX", "one-more"); !ok {
		t.Errorf("the newly-added entry must be present")
	}
	if len(c.data) != bodyCacheCap {
		t.Errorf("entry count must stay capped at %d, got %d", bodyCacheCap, len(c.data))
	}
	assertBodyCacheConsistent(t, c)
}

// Overwriting an existing key right at bodyCacheCap must not evict
// anything: it is not a new entry (order's own length does not grow),
// so there is nothing to make room for.
func TestBodyCacheOverwriteAtCapEvictsNothing(t *testing.T) {
	c := newBodyCache()
	for i := 0; i < bodyCacheCap; i++ {
		c.set("acct", "INBOX", string(rune('a'+i)), "body")
	}
	c.set("acct", "INBOX", "a", "body-updated")

	got, ok := c.get("acct", "INBOX", "a")
	if !ok || got != "body-updated" {
		t.Errorf("id 'a': got %q, ok=%v, want %q, ok=true", got, ok, "body-updated")
	}
	if _, ok := c.get("acct", "INBOX", string(rune('a'+bodyCacheCap-1))); !ok {
		t.Errorf("the last entry must still be there -- an overwrite must not have evicted it")
	}
	if len(c.data) != bodyCacheCap {
		t.Errorf("entry count must stay exactly %d, got %d", bodyCacheCap, len(c.data))
	}
	assertBodyCacheConsistent(t, c)
}

// Past bodyCacheMaxBytes, the oldest entries are evicted (possibly
// more than one at a time) to make room, independently of
// bodyCacheCap -- a handful of large attachments must not be allowed
// to balloon this past its own byte budget just because the entry
// COUNT is still well under cap.
func TestBodyCacheEvictsPastMaxBytes(t *testing.T) {
	c := newBodyCache()
	big := make([]byte, bodyCacheMaxBytes/2+1)
	c.set("acct", "INBOX", "1", string(big))
	c.set("acct", "INBOX", "2", string(big))
	// Together, "1" and "2" already exceed bodyCacheMaxBytes: adding a
	// third same-sized entry must evict enough of the oldest ones
	// (here, both) to fit, not just the single oldest.
	c.set("acct", "INBOX", "3", string(big))

	if _, ok := c.get("acct", "INBOX", "1"); ok {
		t.Errorf("id 1 (oldest) must have been evicted")
	}
	if _, ok := c.get("acct", "INBOX", "2"); ok {
		t.Errorf("id 2 must also have been evicted -- one eviction alone would not fit id 3")
	}
	if _, ok := c.get("acct", "INBOX", "3"); !ok {
		t.Errorf("id 3 (newest) must be present")
	}
	if c.bytes > bodyCacheMaxBytes {
		t.Errorf("total bytes must stay within budget, got %d > %d", c.bytes, bodyCacheMaxBytes)
	}
	assertBodyCacheConsistent(t, c)
}

// A single entry bigger than bodyCacheMaxBytes on its own is simply
// not retained (evicts itself right back out) rather than being kept
// and blowing the whole cache past budget on its own.
func TestBodyCacheSingleEntryLargerThanBudgetIsNotRetained(t *testing.T) {
	c := newBodyCache()
	huge := make([]byte, bodyCacheMaxBytes+1)
	c.set("acct", "INBOX", "huge", string(huge))

	if _, ok := c.get("acct", "INBOX", "huge"); ok {
		t.Errorf("an entry bigger than the whole budget must not be retained")
	}
	if c.bytes != 0 {
		t.Errorf("byte count must settle back to 0, got %d", c.bytes)
	}
	assertBodyCacheConsistent(t, c)
}

// Overwriting an existing entry with a LARGER value updates the byte
// total by the delta, not by double-counting the old size -- and can
// itself trigger eviction of OTHER entries if that delta alone pushes
// the total past budget.
func TestBodyCacheOverwriteWithLargerValueUpdatesByteTotalByDelta(t *testing.T) {
	c := newBodyCache()
	c.set("acct", "INBOX", "1", "short")
	wantBytes := len("short")
	if c.bytes != wantBytes {
		t.Fatalf("setup: bytes = %d, want %d", c.bytes, wantBytes)
	}
	bigger := "much, much longer than the original value"
	c.set("acct", "INBOX", "1", bigger)
	if c.bytes != len(bigger) {
		t.Errorf("bytes after overwrite: got %d, want %d (not %d, the sum)", c.bytes, len(bigger), wantBytes+len(bigger))
	}
	assertBodyCacheConsistent(t, c)
}

// assertBodyCacheConsistent checks bodyCache's own invariant: order and
// data always agree exactly (same keys, no duplicates in order), and
// c.bytes is exactly the sum of every cached value's own length --
// never merely trusting individual get()/set() results to have kept
// these in sync.
func assertBodyCacheConsistent(t *testing.T, c *bodyCache) {
	t.Helper()
	if len(c.order) != len(c.data) {
		t.Errorf("order (%d entries) and data (%d entries) disagree in length", len(c.order), len(c.data))
	}
	seen := map[bodyCacheKey]bool{}
	sum := 0
	for _, k := range c.order {
		if seen[k] {
			t.Errorf("key %+v appears more than once in order", k)
		}
		seen[k] = true
		v, ok := c.data[k]
		if !ok {
			t.Errorf("key %+v is in order but not in data", k)
			continue
		}
		sum += len(v)
	}
	for k := range c.data {
		if !seen[k] {
			t.Errorf("key %+v is in data but not in order", k)
		}
	}
	if sum != c.bytes {
		t.Errorf("c.bytes = %d, but summing every cached value's own length gives %d", c.bytes, sum)
	}
}
