package main

import (
	"context"
	"sync"
	"time"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
	"github.com/yoshphys/goda-himalaya.vim/mailmime"
)

// indexMailboxByRead walks mailbox's envelopes page by page, fetching and
// indexing the body of any message not already in store (himalaya's own
// envelope list carries headers only, never the body). It keeps
// store's Status up to date for fulltextStatus to report, and runs until
// it reaches the end of the mailbox or ctx is cancelled.
//
// One himalaya process, so one login, per message read, and each read
// whole, attachments included: what indexMailbox falls back to for an
// account with no IMAP backend (see syncMailbox for the IMAP way).
//
// The caller must already own the run (store.TryStart returned true);
// indexMailboxByRead ends it, with Running false, whatever happens.
//
// Deliberately not himalayacli.Client's or fulltext.Store's concern: this
// is the one place that knows both, so the two packages stay independent
// of each other.
func indexMailboxByRead(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string) {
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
		byID := make(map[string]himalayacli.Envelope, len(envelopes))
		ids := make([]string, 0, len(envelopes))
		for _, e := range envelopes {
			byID[e.ID] = e
			ids = append(ids, e.ID)
		}
		// One look at the index for the whole page, then the bodies
		// fetched without holding it, then one write: the index is held
		// only briefly, so a finder in another Vim can search meanwhile
		// (see fulltext's handle.go).
		missing, err := store.Missing(account, mailbox, ids)
		if err != nil {
			// The index itself is unusable (e.g. locked by another
			// process): every later page would fail the same way.
			st.Error = err.Error()
			return
		}
		var docs []fulltext.Doc
		for _, id := range missing {
			if ctx.Err() != nil {
				break
			}
			// One message failing to fetch or parse is skipped, not fatal.
			raw, err := client.Read(ctx, account, mailbox, id, false)
			if err != nil {
				continue
			}
			parsed, err := mailmime.Parse(raw)
			if err != nil {
				continue
			}
			e := byID[id]
			docs = append(docs, indexDoc(account, mailbox, id, e.Subject, e.Date, parsed))
		}
		// Written even when cancelled part way: what was fetched is kept.
		if err := store.IndexBatch(account, docs); err != nil {
			st.Error = err.Error()
			return
		}
		st.Indexed += len(docs)
		store.SetStatus(account, mailbox, st)
		if ctx.Err() != nil {
			return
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
// The reindexed doc's displayed Date is whatever raw Date header
// mailmime.Parse found, not himalaya's own RFC 3339 (indexMailbox's
// source for it, via the envelope listing) -- refetching the envelope
// itself just for that would cost another himalaya call per batch. The
// time the index searches and sorts by is parsed from either form the
// same way (see fulltext's parseDate), so only the display differs.
func reindexMoved(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, from, to string, ids []string) {
	// A message moved into a synced mailbox is indexed there, as is one
	// that was indexed where it came from; any other is left alone, so
	// an account nothing was indexed for stays without an index.
	_, toSynced, _ := store.SyncState(account, to)
	for _, id := range ids {
		if ctx.Err() != nil {
			return
		}
		had, err := store.Has(account, from, id)
		if err != nil {
			continue
		}
		if had {
			store.Delete(account, from, id)
		}
		if !had && !toSynced {
			continue
		}
		raw, err := client.Read(ctx, account, to, id, false)
		if err != nil {
			continue
		}
		parsed, err := mailmime.Parse(raw)
		if err != nil {
			continue
		}
		store.Index(indexDoc(account, to, id, parsed.Subject, parsed.Date, parsed))
	}
}

// indexDoc is the full-text index's document for message id of
// account/mailbox, parsed from its raw bytes. {subject} and {date} are
// passed apart from {parsed} so a caller holding the envelope can give
// its own: himalaya's decoded subject and RFC 3339 date.
func indexDoc(account, mailbox, id, subject, date string, parsed mailmime.Message) fulltext.Doc {
	if subject == "" {
		subject = parsed.Subject
	}
	if date == "" {
		date = parsed.Date
	}
	return fulltext.Doc{
		Account:     account,
		Mailbox:     mailbox,
		ID:          id,
		MessageID:   parsed.MessageID,
		Subject:     subject,
		From:        parsed.From,
		To:          parsed.To,
		Cc:          parsed.Cc,
		Date:        date,
		Attachments: parsed.Attachments,
		Body:        parsed.SearchText(),
	}
}

// indexQueue indexes, a few seconds later and in one batch, messages the
// plugin fetched anyway (to read or preview them, or ahead of that), into
// the mailboxes being kept indexed: those an indexing run has synced
// before (fulltext.Store.SyncState). Mail read between two runs is then
// searchable at once, at no extra fetch.
type indexQueue struct {
	store *fulltext.Store
	mu    sync.Mutex
	queue map[string][]queuedMessage // by account
	timer *time.Timer
}

type queuedMessage struct {
	mailbox, id, raw string
}

// indexQueueDelay is how long indexQueue gathers messages before writing
// them, so a burst of reads (holding j over a list) is one write.
const indexQueueDelay = 3 * time.Second

func newIndexQueue(store *fulltext.Store) *indexQueue {
	return &indexQueue{store: store, queue: map[string][]queuedMessage{}}
}

// add queues message id of account/mailbox, {raw} its bytes. Cheap: the
// parse and the index are left to the flush, and only for a mailbox
// that is synced.
func (q *indexQueue) add(account, mailbox, id, raw string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.queue[account] = append(q.queue[account], queuedMessage{mailbox, id, raw})
	if q.timer == nil {
		q.timer = time.AfterFunc(indexQueueDelay, q.flush)
	}
}

func (q *indexQueue) flush() {
	q.mu.Lock()
	queue := q.queue
	q.queue = map[string][]queuedMessage{}
	q.timer = nil
	q.mu.Unlock()
	for account, msgs := range queue {
		synced := map[string]bool{}
		var docs []fulltext.Doc
		for _, m := range msgs {
			ok, seen := synced[m.mailbox]
			if !seen {
				_, ok, _ = q.store.SyncState(account, m.mailbox)
				synced[m.mailbox] = ok
			}
			if !ok {
				continue
			}
			parsed, err := mailmime.Parse(m.raw)
			if err != nil {
				continue
			}
			docs = append(docs, indexDoc(account, m.mailbox, m.id, "", "", parsed))
		}
		if len(docs) > 0 {
			q.store.IndexBatch(account, docs)
		}
	}
}
