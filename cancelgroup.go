package main

import (
	"context"
	"sync"
)

// cancelGroup tracks at most one in-flight cancelable operation per key,
// canceling whichever one is currently registered for a key before a new
// one replaces it. Used by the async RPCs a later call of the same shape
// can supersede (searchAsync, listMore, mailboxViewMore): a second call
// for the same key (same account/mailbox, or same mailbox view's own
// sources) kills the first one's still-running himalaya subprocess
// (himalayacli.Client runs every command via exec.CommandContext, which
// honors context cancellation) instead of leaving it to run to
// completion for an answer Vim has already discarded as stale -- e.g.
// repeated <C-s> against the same search form, or a reload superseding
// an in-flight load-more for the same mailbox.
type cancelGroup struct {
	mu      sync.Mutex
	current map[string]*cancelEntry
	seq     uint64
}

type cancelEntry struct {
	id     uint64
	cancel context.CancelFunc
}

func newCancelGroup() *cancelGroup {
	return &cancelGroup{current: map[string]*cancelEntry{}}
}

// start cancels {key}'s own previous operation, if any, registers the
// new one, and returns its context plus a done func the caller must
// call exactly once (typically deferred) when the operation finishes.
// done only unregisters this operation's own entry, never a newer one
// that has since replaced it for the same key (compared by id, not by
// the cancelEntry pointer, since a slow operation's own cleanup running
// after a fresher one has already started must not clobber it).
func (g *cancelGroup) start(parent context.Context, key string) (context.Context, func()) {
	ctx, cancel := context.WithCancel(parent)
	g.mu.Lock()
	g.seq++
	id := g.seq
	if prev, ok := g.current[key]; ok {
		prev.cancel()
	}
	g.current[key] = &cancelEntry{id: id, cancel: cancel}
	g.mu.Unlock()
	done := func() {
		g.mu.Lock()
		if cur, ok := g.current[key]; ok && cur.id == id {
			delete(g.current, key)
		}
		g.mu.Unlock()
		// Releases this operation's own context resources once it is
		// done, win or lose: if it was superseded, the entry above was
		// already someone else's by the time we get here (cur.id != id,
		// deliberately left alone), but THIS cancel is still ours alone
		// (context.CancelFunc, like every other call here, only ever
		// affects the one context start() handed back for this id) --
		// skipping it would leak this context's own registration in its
		// parent (p.bg) for the rest of the process's life, one more
		// entry per listMore/searchAsync/mailboxViewMore call ever made.
		cancel()
	}
	return ctx, done
}
