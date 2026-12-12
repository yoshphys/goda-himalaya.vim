package main

import (
	"sync"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// cache holds the last-fetched envelopes per (account, mailbox, page), so
// repeated reads (e.g. a fuzzy-search keystroke) don't reshell to himalaya.
// Cleared per (account, mailbox) by invalidate, called after any mutating
// action (read/flag/move/copy/delete) affecting that mailbox, or per
// account by invalidateAccount when the affected mailbox is not known.
//
// set takes the generation generation() returned right before the fetch
// it is the result of was started, and silently discards the write if
// invalidate/invalidateAccount has since bumped it: a fetch slow enough
// to still be in flight when a mutating action's own invalidate runs
// would otherwise land after it and resurrect exactly the stale data
// that invalidate was meant to drop (a real risk for the background
// fetches -- warmInboxes, listMore, mailboxViewMore -- this plugin
// already starts without waiting for them; any set() done synchronously
// right after its own fetch, before anything else could possibly
// invalidate it, is unaffected either way).
//
// data and gen are deliberately two separate maps, not one combined
// one: they are keyed at different granularity (data per (account,
// mailbox, PAGE); gen per (account, mailbox) only, one generation
// shared by every one of that mailbox's own pages), and more
// importantly have different lifetimes. invalidate/invalidateAccount
// delete data's own entries outright (there is no reason to keep
// serving envelopes already known stale), but only ever INCREMENT
// gen's (never delete them) -- a gen entry, once generation() has
// created it, lives for the rest of this process. set()'s own
// stale-write rejection (this file's own doc comment above) depends
// on exactly that asymmetry: a fetch started, then invalidated, then
// landing late must still find its own (now-higher) generation to
// compare against and lose, even though the data it would have
// written was already dropped. A FLAT merge (one map keyed like data,
// each entry also carrying its own generation) would break this,
// forcing a generation to share its own entry's lifetime and
// disappear the moment that entry's data is dropped -- exactly what
// this is designed to outlive. A NESTED merge (one map keyed like
// gen, each entry holding its own generation plus a page->envelopes
// map, invalidate clearing just the inner map) could preserve the
// asymmetry instead; it just is not worth the extra structure while
// two plain maps already do the job this simply.
type cache struct {
	mu   sync.Mutex
	data map[cacheKey][]himalayacli.Envelope
	gen  map[genKey]int64
}

// pageSize is part of the key (not just page) so that two callers
// asking for the same (account, mailbox, page) under different
// page_size settings -- e.g. a custom_mailbox source overriding it
// while that account's own envelope-list buffer uses its own default
// -- never collide: each page_size gets its own, independently
// correct, cached slice instead of one clobbering the other's.
type cacheKey struct {
	account, mailbox string
	page             int
	pageSize         int
}

type genKey struct {
	account, mailbox string
}

func newCache() *cache {
	return &cache{data: map[cacheKey][]himalayacli.Envelope{}, gen: map[genKey]int64{}}
}

func (c *cache) get(account, mailbox string, page, pageSize int) ([]himalayacli.Envelope, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	v, ok := c.data[cacheKey{account, mailbox, page, pageSize}]
	return v, ok
}

// generation is (account, mailbox)'s current generation (0 if never
// invalidated): call this right before starting a fetch, and pass what
// it returns to the matching set() once that fetch comes back. This
// always leaves an explicit entry behind (even a fresh 0), so that an
// invalidate racing with the fetch this starts -- which only bumps
// entries it finds already present -- is guaranteed to find and bump
// this one rather than missing it outright for never having been
// touched before.
func (c *cache) generation(account, mailbox string) int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	k := genKey{account, mailbox}
	g, ok := c.gen[k]
	if !ok {
		c.gen[k] = 0
	}
	return g
}

func (c *cache) set(account, mailbox string, page, pageSize int, envelopes []himalayacli.Envelope, gen int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.gen[genKey{account, mailbox}] != gen {
		return
	}
	c.data[cacheKey{account, mailbox, page, pageSize}] = envelopes
}

func (c *cache) invalidate(account, mailbox string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.gen[genKey{account, mailbox}]++
	for k := range c.data {
		if k.account == account && k.mailbox == mailbox {
			delete(c.data, k)
		}
	}
}

func (c *cache) invalidateAccount(account string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for k := range c.gen {
		if k.account == account {
			c.gen[k]++
		}
	}
	for k := range c.data {
		if k.account == account {
			delete(c.data, k)
		}
	}
}

// bodyCache holds the last-fetched raw RFC 5322 bytes of a handful of
// messages, keyed by (account, mailbox, id) -- unlike cache above, this
// is never invalidated by a flag/move/copy/delete: a message's own BODY
// never changes once it exists (only its flags/location can), and an id
// never collides across mailboxes (an IMAP UID is unique within its own
// mailbox for as long as that mailbox's own UIDVALIDITY stays the
// same, see RFC 3501 -- true for the life of this process in
// practice, a UIDVALIDITY change being a rare, whole-mailbox event),
// so a stale entry for one that has since moved or been deleted is
// simply inert, never served for the wrong message. See
// readRaw (main.go) for who reads/writes this, and prefetchRead for who
// warms it ahead of actually being asked.
//
// Bounded, both by entry count (bodyCacheCap) and by total bytes
// (bodyCacheMaxBytes), with plain FIFO eviction (order, oldest first):
// unlike the envelope cache above (small, metadata-only rows), a
// message's own raw bytes can run from a few KB to several MB with
// attachments -- prefetchRead in particular has no idea how big a
// given message is before it fetches it, so a count alone could still
// let a handful of large attachments balloon this well past what the
// count cap alone was meant to bound -- so this needs an actual cap on
// both axes, not just "whatever this session happens to accumulate".
// It only exists to make a RECENTLY-nearby message's preview/open
// instant, never to serve as a long-term store, so plain FIFO (no real
// LRU bookkeeping) is enough: nothing here needs to outlive the cursor
// long since having moved on.
type bodyCache struct {
	mu    sync.Mutex
	data  map[bodyCacheKey]string
	order []bodyCacheKey
	bytes int
}

type bodyCacheKey struct {
	account, mailbox, id string
}

// bodyCacheCap is bodyCache's own max entry count (see its doc comment).
const bodyCacheCap = 200

// bodyCacheMaxBytes is bodyCache's own max total size, in bytes, of
// every cached entry's own raw bytes combined (see its doc comment).
const bodyCacheMaxBytes = 64 << 20 // 64 MiB

func newBodyCache() *bodyCache {
	return &bodyCache{data: map[bodyCacheKey]string{}}
}

func (c *bodyCache) get(account, mailbox, id string) (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	v, ok := c.data[bodyCacheKey{account, mailbox, id}]
	return v, ok
}

// set overwrites {key}'s own entry in place (keeping its original
// insertion position in order, not bumping it to the back) if already
// present, otherwise appends it, evicting the oldest entries first
// (possibly more than one, e.g. a single huge new entry past
// bodyCacheMaxBytes on its own) until back within both bodyCacheCap
// and bodyCacheMaxBytes. {raw} is never empty in practice (readRaw's
// own caller already treats that as an error, never a body worth
// caching), but an empty one is accepted here as any other value would
// be -- this has no opinion of its own on that.
func (c *bodyCache) set(account, mailbox, id, raw string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	k := bodyCacheKey{account, mailbox, id}
	if old, exists := c.data[k]; exists {
		c.bytes += len(raw) - len(old)
		c.data[k] = raw
		c.evictLocked()
		return
	}
	c.data[k] = raw
	c.order = append(c.order, k)
	c.bytes += len(raw)
	c.evictLocked()
}

// evictLocked drops the oldest entries (order[0] first) until back
// within both bodyCacheCap and bodyCacheMaxBytes, or there is nothing
// left to drop. Callers must hold c.mu.
func (c *bodyCache) evictLocked() {
	for len(c.order) > 0 && (len(c.order) > bodyCacheCap || c.bytes > bodyCacheMaxBytes) {
		oldest := c.order[0]
		c.order = c.order[1:]
		c.bytes -= len(c.data[oldest])
		delete(c.data, oldest)
	}
}
