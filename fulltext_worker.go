package main

import (
	"context"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
	"github.com/yoshphys/goda-himalaya.vim/mailmime"
)

// indexMailbox walks mailbox's envelopes page by page, fetching and
// indexing the body of any message not already in store (himalaya's own
// envelope list carries headers only, never the body). It keeps
// store's Status up to date for fulltextStatus to report, and runs until
// it reaches the end of the mailbox or ctx is cancelled.
//
// The caller must already own the run (store.TryStart returned true);
// indexMailbox ends it, with Running false, whatever happens.
//
// Deliberately not himalayacli.Client's or fulltext.Store's concern: this
// is the one place that knows both, so the two packages stay independent
// of each other.
func indexMailbox(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string) {
	const pageSize = 50
	st := fulltext.Status{Running: true}
	defer func() {
		st.Running = false
		store.SetStatus(account, mailbox, st)
	}()

	for page := 1; ; page++ {
		envelopes, err := client.Envelopes(ctx, account, mailbox, page, pageSize)
		if err != nil {
			if ctx.Err() == nil {
				st.Error = err.Error()
			}
			return
		}
		for _, e := range envelopes {
			if ctx.Err() != nil {
				return
			}
			has, err := store.Has(account, mailbox, e.ID)
			if err != nil {
				// The index itself is unusable (e.g. locked by another
				// process): every later message would fail the same way.
				st.Error = err.Error()
				return
			}
			if has {
				continue
			}
			// One message failing to fetch or parse is skipped, not fatal.
			raw, err := client.Read(ctx, account, mailbox, e.ID, false)
			if err != nil {
				continue
			}
			parsed, err := mailmime.Parse(raw)
			if err != nil {
				continue
			}
			body := parsed.Body
			if err := store.Index(fulltext.Doc{
				Account: account,
				Mailbox: mailbox,
				ID:      e.ID,
				Subject: e.Subject,
				From:    e.Sender,
				Date:    e.Date,
				Body:    body,
			}); err != nil {
				st.Error = err.Error()
				return
			}
			st.Indexed++
			store.SetStatus(account, mailbox, st)
		}
		if len(envelopes) < pageSize {
			return
		}
	}
}

// reindexMoved updates account's full-text index after ids moved from
// {from} to {to} (see fulltextReindexMoved in main.go, and auto_index in
// goda_himalaya#config()): removes each one's stale (from, id) doc and
// re-adds it at (to, id), since a move changes no message content but
// does change where this index would otherwise still think it lives.
// Needs each message's body again (move() itself is never given it) --
// one himalaya read per id, the same cost indexMailbox already pays for
// a never-before-seen message. Best effort, in indexMailbox's own
// style: one id failing to fetch or parse is skipped, not fatal to the
// rest.
//
// The reindexed doc's Date ends up as whatever raw Date header
// mailmime.Parse found, not himalaya's own RFC 3339 (indexMailbox's
// source for it, via the envelope listing) -- refetching the envelope
// itself just for that would cost another himalaya call per batch for a
// field only ever displayed, not parsed back out of this index. A
// known, display-only inconsistency for a message indexed this way.
func reindexMoved(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, from, to string, ids []string) {
	for _, id := range ids {
		if ctx.Err() != nil {
			return
		}
		store.Delete(account, from, id)
		raw, err := client.Read(ctx, account, to, id, false)
		if err != nil {
			continue
		}
		parsed, err := mailmime.Parse(raw)
		if err != nil {
			continue
		}
		store.Index(fulltext.Doc{
			Account: account,
			Mailbox: to,
			ID:      id,
			Subject: parsed.Subject,
			From:    parsed.From,
			Date:    parsed.Date,
			Body:    parsed.Body,
		})
	}
}
