// Command goda-himalaya.vim is a himalaya CLI (github.com/pimalaya/himalaya)
// frontend for Vim/Neovim, built on goda.vim. Unlike goda-term.vim or
// goda-cmp.vim, there is no separate configuration module wrapping it: this
// is the binary's own main package.
package main

import (
	"context"
	"sync"

	"github.com/Shougo/goda.vim/host"
	"github.com/Shougo/goda.vim/sdk"
	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// PluginName is the name of the plugin: goda#request('himalaya', ...).
const PluginName = "himalaya"

// ScriptVersion is the Vim script version this binary goes with (see
// s:version in autoload/goda_himalaya.vim). Bump both together when they no
// longer work together.
const ScriptVersion = 2

type plugin struct {
	client   himalayacli.Client
	cache    *cache
	bodies   *bodyCache
	fulltext *fulltext.Store
	// cancels tracks searchAsync/listMore/mailboxViewMore's own
	// in-flight background fetch per key, so a later call for the same
	// key (see each handler's own doc comment) cancels the earlier
	// one's still-running himalaya subprocess instead of leaving it to
	// run to completion for an answer Vim has already discarded.
	cancels *cancelGroup
	// prefetchSem caps how many prefetchRead fetches ever run at once,
	// PLUGIN-WIDE, not per call: Vim sends one prefetchRead per
	// CursorMoved batch (often just a single new id at a time, e.g.
	// holding `j` to scroll), so a per-call semaphore alone would do
	// nothing to bound the total -- dozens of overlapping calls could
	// otherwise each start their own couple of fetches, adding up to
	// far more concurrent himalaya subprocesses (so more concurrent
	// IMAP logins) than intended. See prefetchRead.
	prefetchSem chan struct{}
	// prefetchBacklog caps how many prefetchRead fetches can be queued
	// (accepted but still waiting for a prefetchSem slot) at once, on
	// top of prefetchSem's own cap on how many of those actually run
	// concurrently -- see prefetchBacklogLimit's own doc comment for
	// why this exists at all.
	prefetchBacklog chan struct{}
	// indexMailboxSem caps how many indexMailbox passes (fulltextIndex)
	// ever run at once, PLUGIN-WIDE: auto_index (goda_himalaya#config())
	// starts one per real mailbox of every auto_index account as soon
	// as it is configured, which with no cap at all would open as many
	// concurrent IMAP connections as there are mailboxes across every
	// such account -- exactly the kind of burst a mail provider's own
	// per-account connection limit exists to reject.
	indexMailboxSem chan struct{}
	// bg is the context background work (full-text indexing) runs under,
	// outliving any one request; Close cancels it.
	bg     context.Context
	stopBg context.CancelFunc
}

func newPlugin() plugin {
	bg, stop := context.WithCancel(context.Background())
	p := plugin{cache: newCache(), bodies: newBodyCache(), fulltext: fulltext.NewStore(), cancels: newCancelGroup(),
		prefetchSem:     make(chan struct{}, prefetchReadConcurrency),
		prefetchBacklog: make(chan struct{}, prefetchBacklogLimit),
		indexMailboxSem: make(chan struct{}, indexMailboxConcurrency), bg: bg, stopBg: stop}
	go p.warmInboxes()
	return p
}

// startupInboxPages is how many pages of each account's inbox
// warmInboxes prefetches.
const startupInboxPages = 1

// warmInboxes prefetches every account's own inbox (its first
// startupInboxPages pages) into the cache as soon as the plugin starts,
// so the first real request for it (goda_himalaya#list() on an account's own
// inbox, or a registered mailbox view whose own sources include it)
// finds it already cached instead of waiting on himalaya itself. An account
// whose inbox cannot be found is left out rather than failing the whole
// thing. Errors are not reported anywhere: a slow or failed warm-up
// just means that first real request pays for it instead, exactly as
// if this had never run -- the same fallback an account configured
// (Vim-side only; this runs before goda_himalaya#config() could even tell
// it) with a non-zero goda_himalaya#account_page_size() gets here too,
// page size 0 below never matching that account's own cache key once
// list() actually asks for it.
func (p plugin) warmInboxes() {
	accounts, err := p.client.Accounts(p.bg)
	if err != nil {
		return
	}
	for _, acc := range accounts {
		mailboxes, err := p.client.Mailboxes(p.bg, acc.Name)
		if err != nil {
			continue
		}
		inbox := inboxMailboxName(mailboxes)
		if inbox == "" {
			continue
		}
		for page := 1; page <= startupInboxPages; page++ {
			gen := p.cache.generation(acc.Name, inbox)
			envelopes, err := p.client.Envelopes(p.bg, acc.Name, inbox, page, 0)
			if err != nil || len(envelopes) == 0 {
				break
			}
			p.cache.set(acc.Name, inbox, page, 0, envelopes, gen)
		}
	}
}

func (plugin) Name() string { return PluginName }

func (plugin) ScriptVersion() int { return ScriptVersion }

func (p plugin) Handlers() map[string]sdk.Handler {
	return map[string]sdk.Handler{
		"accounts":             p.accounts,
		"mailboxes":            p.mailboxes,
		"mailboxesAsync":       p.mailboxesAsync,
		"list":                 p.list,
		"listMore":             p.listMore,
		"searchAsync":          p.searchAsync,
		"fuzzySearch":          p.fuzzySearch,
		"read":                 p.read,
		"readable":             p.readable,
		"html":                 p.html,
		"downloadAttachments":  p.downloadAttachments,
		"mailboxViewMore":      p.mailboxViewMore,
		"prefetchRead":         p.prefetchRead,
		"composeDraft":         p.composeDraft,
		"replyDraft":           p.replyDraft,
		"forwardDraft":         p.forwardDraft,
		"formatDraft":          p.formatDraft,
		"parseDraft":           p.parseDraft,
		"send":                 p.send,
		"saveDraft":            p.saveDraft,
		"flag":                 p.flag,
		"move":                 p.move,
		"copy":                 p.copy,
		"delete":               p.delete,
		"fulltextIndex":        p.fulltextIndex,
		"fulltextStatus":       p.fulltextStatus,
		"fulltextSearch":       p.fulltextSearch,
		"fulltextRemove":       p.fulltextRemove,
		"fulltextReindexMoved": p.fulltextReindexMoved,
		"fulltextIndexDir":     p.fulltextIndexDir,
		"matchEnvelopes":       p.matchEnvelopes,
	}
}

func (p plugin) accounts(ctx context.Context, h sdk.Host, params []any) (any, error) {
	accounts, err := p.client.Accounts(ctx)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(accounts)
}

func (p plugin) mailboxes(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account string
	if err := sdk.DecodeArgs(params, &account); err != nil {
		return nil, err
	}
	mailboxes, err := p.client.Mailboxes(ctx, account)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(mailboxes)
}

// mailboxesAsyncResult is what mailboxesAsync's background fetch pushes
// back via sdk.Host.Notify once it finishes.
type mailboxesAsyncResult struct {
	Mailboxes []himalayacli.Mailbox `json:"mailboxes"`
	Error     string                `json:"error"`
}

// mailboxesAsync is mailboxes' asynchronous equivalent: starts a
// background fetch of {account}'s own mailboxes, returning immediately
// (true) without waiting for it. See searchAsync for {callback}/{token}'s
// own meaning; identical here.
//
// Unlike listMore/searchAsync/mailboxViewMore, this runs with no
// cancelGroup key: those exist for a single buffer's own self-
// superseding fetch, where a second call for the same key is always a
// deliberate "the first answer is now stale, drop it." Here, independent
// callers can legitimately want the same account's mailboxes around the
// same time -- goda-himalaya-switcher's own batched badge fetch (one call per
// registered account), its own expand() (reusing whichever of those is
// still in flight for the account just expanded), and goda-himalaya-move's
// picker each may ask for the same account without the others even being
// aware of it. Cancelling the earlier one in that case would mean its
// own caller never hears back at all (Vim's own pending/spinner state
// for it would then never clear), so every call here just gets its own
// independent answer instead.
func (p plugin) mailboxesAsync(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var account string
	if err := sdk.DecodeArgs(params, &callback, &token, &account); err != nil {
		return nil, err
	}
	go func() {
		mailboxes, err := p.client.Mailboxes(p.bg, account)
		result := mailboxesAsyncResult{Mailboxes: mailboxes}
		if err != nil {
			result.Error = err.Error()
		}
		h.Notify(p.bg, callback, token, result)
	}()
	return true, nil
}

// Close implements sdk.Closer: it stops any indexing pass still running,
// then closes the full-text indexes, so none is left half-written.
func (p plugin) Close(ctx context.Context) error {
	p.stopBg()
	return p.fulltext.Close()
}

// cachedEnvelopes returns {account}/{mailbox}'s own page {page}, at
// page size {pageSize} (<= 0 leaves it to himalaya's own configured
// default; see Client.Envelopes): from p.cache when {refresh} is false
// and it is already there, else by fetching it fresh (synchronously,
// via p.client.Envelopes) and caching the result -- the common body of
// list() and fuzzySearch() below (page 1, {refresh} always false
// there), and of sourcePage()'s own plain-listing branch (merge.go).
// Not used by listMore() itself: that one's own fetch runs in a
// background goroutine, so it must capture its own generation
// synchronously, before starting that goroutine (same reason cache.go's
// own set() doc comment gives for generation() itself) -- folding that
// into this helper would move the capture to the wrong side of the
// "goroutine or not" boundary.
func (p plugin) cachedEnvelopes(ctx context.Context, account, mailbox string, page, pageSize int, refresh bool) ([]himalayacli.Envelope, error) {
	if refresh {
		p.cache.invalidate(account, mailbox)
	} else if envelopes, ok := p.cache.get(account, mailbox, page, pageSize); ok {
		return envelopes, nil
	}
	gen := p.cache.generation(account, mailbox)
	envelopes, err := p.client.Envelopes(ctx, account, mailbox, page, pageSize)
	if err != nil {
		return nil, err
	}
	p.cache.set(account, mailbox, page, pageSize, envelopes, gen)
	return envelopes, nil
}

// list is page {page} of {mailbox}'s envelopes, from the cache unless
// {refresh} (optional, default false) asks to fetch them again, at
// page size {pageSize} (optional, default 0: himalaya's own configured
// default) -- goda_himalaya#list() itself always passes that account's
// own goda_himalaya#account_page_size().
func (p plugin) list(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	var page int
	var refresh bool
	var pageSize int
	if err := sdk.DecodeArgs(params, &account, &mailbox, &page, sdk.Optional(&refresh), sdk.Optional(&pageSize)); err != nil {
		return nil, err
	}
	envelopes, err := p.cachedEnvelopes(ctx, account, mailbox, page, pageSize, refresh)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(envelopes)
}

// listMoreResult is what listMore's background fetch pushes back via
// sdk.Host.Notify once it finishes: see mailboxViewMoreResult
// (mailboxview.go) for the same shape and the same meaning of an empty,
// error-less Envelopes.
type listMoreResult struct {
	Envelopes []himalayacli.Envelope `json:"envelopes"`
	Error     string                 `json:"error"`
}

// listMore is list's asynchronous equivalent, for an envelope-list
// buffer's own "load more as the cursor nears the bottom": starts a
// background fetch of {account}/{mailbox}'s page {page} (cached the
// same as list, once it lands), then returns immediately (true)
// without waiting for it. See mailboxViewMore (mailboxview.go) for
// {callback}/{token}'s own meaning; identical here.
//
// Keyed (see cancelGroup) by (account, mailbox) alone, not page: this
// account/mailbox's own envelope-list buffer only ever has one
// load-more in flight at a time (Vim's own b:himalaya_loading_more
// guards that), so a second call here for the same account/mailbox is
// always a supersession -- the one real case being a reload, which
// also bumps b:himalaya_load_more_request_id and discards this one's
// own answer as stale even without this cancellation -- never two
// genuinely concurrent, both-wanted requests.
func (p plugin) listMore(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var account, mailbox string
	var page int
	var pageSize int
	if err := sdk.DecodeArgs(params, &callback, &token, &account, &mailbox, &page, sdk.Optional(&pageSize)); err != nil {
		return nil, err
	}
	gen := p.cache.generation(account, mailbox)
	reqCtx, done := p.cancels.start(p.bg, "listMore\x00"+account+"\x00"+mailbox)
	go func() {
		defer done()
		envelopes, err := p.client.Envelopes(reqCtx, account, mailbox, page, pageSize)
		if reqCtx.Err() != nil {
			return // superseded; Vim has already moved on
		}
		result := listMoreResult{Envelopes: envelopes}
		if err != nil {
			result.Error = err.Error()
		} else {
			p.cache.set(account, mailbox, page, pageSize, envelopes, gen)
		}
		h.Notify(p.bg, callback, token, result)
	}()
	return true, nil
}

// searchAsyncResult is what searchAsync's background fetch pushes back
// via sdk.Host.Notify once it finishes. Shaped like listMoreResult: an
// empty, error-less Envelopes is a legitimate "nothing matched" answer,
// not a failure.
type searchAsyncResult struct {
	Envelopes []himalayacli.Envelope `json:"envelopes"`
	Error     string                 `json:"error"`
}

// searchAsync starts a background himalaya envelope search and returns
// immediately (true), notifying {callback} once it finishes. himalaya's
// own search has no bound on how long it takes -- a slow backend's own
// IMAP SEARCH can run minutes against a large mailbox -- so this is the
// only way Vim ever runs one; there is no synchronous equivalent.
//
// Keyed (see cancelGroup) by (account, mailbox): the search form is
// scoped to one of those at a time, so pressing <C-s> again against the
// same form before the first search lands cancels it outright, killing
// its own still-running himalaya subprocess, rather than leaving a slow
// IMAP SEARCH to run to completion for an answer Vim has already
// discarded as stale.
func (p plugin) searchAsync(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var account, mailbox, query string
	var pageSize int
	if err := sdk.DecodeArgs(params, &callback, &token, &account, &mailbox, &query, sdk.Optional(&pageSize)); err != nil {
		return nil, err
	}
	reqCtx, done := p.cancels.start(p.bg, "search\x00"+account+"\x00"+mailbox)
	go func() {
		defer done()
		envelopes, err := p.client.Search(reqCtx, account, mailbox, query, 0, pageSize)
		if reqCtx.Err() != nil {
			return // superseded; Vim has already moved on
		}
		result := searchAsyncResult{Envelopes: envelopes}
		if err != nil {
			result.Error = err.Error()
		}
		h.Notify(p.bg, callback, token, result)
	}()
	return true, nil
}

// fuzzySearch scores {mailbox}'s already-fetched envelopes (page 1, the
// envelope-list buffer's own cache) against query by subject and sender,
// using sahilm/fuzzy. Unlike search, this never shells out to himalaya
// itself beyond what list() would anyway; empty query returns them in
// their given order.
func (p plugin) fuzzySearch(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, query string
	var pageSize int
	if err := sdk.DecodeArgs(params, &account, &mailbox, &query, sdk.Optional(&pageSize)); err != nil {
		return nil, err
	}
	// {pageSize} must match whatever list() itself used for page 1 (see
	// this function's own doc comment: "reuses whatever
	// goda_himalaya#list() already cached"), since it is now part of the
	// cache key (cache.go) -- goda_himalaya#fuzzy_search() always passes
	// that account's own goda_himalaya#account_page_size(), the same one
	// goda_himalaya#list() itself would.
	envelopes, err := p.cachedEnvelopes(ctx, account, mailbox, 1, pageSize, false)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(fuzzySearch(envelopes, query))
}

// readRaw fetches message id's own raw RFC 5322 bytes, invalidating
// {account}/{mailbox}'s own list cache when markSeen is true (its
// unread counts/flags just changed server-side) -- the common first
// step of read/readable/html below, which only differ in what they do
// with the raw bytes afterward.
//
// p.bodies (see cache.go's own doc comment on bodyCache) is always
// consulted first. On a hit with markSeen false, that is the whole
// answer -- no himalaya call at all. On a hit with markSeen true, the
// body itself is already known (a message's own raw bytes never go
// stale the way its flags do), so there is no reason to re-download
// it just to flip one flag -- only p.client.Flag's own small STORE
// command actually runs, same effect goda_himalaya#flag() itself
// produces for 'seen', and the cached bytes are returned as is. Should
// THAT return an error outright (e.g. the account/mailbox itself is
// unreachable), this falls through to a full p.client.Read exactly as
// a cache miss would, so an outright-failed shortcut is never worse
// than not having tried one. What this canNOT catch: a STORE against
// a UID that is no longer there at all (the message moved or was
// deleted elsewhere since this was cached) commonly still reports
// success with nothing matched, rather than an error -- IMAP servers
// are not required to flag that as a failure. In that one case the
// shortcut returns stale-but-genuine bytes for the right message, just
// without the server-side 'seen' flag actually having been set on
// whatever mailbox it now lives in (the Vim side still shows it as
// read locally either way). A genuine miss always goes through
// p.client.Read regardless of markSeen, and writes the result into
// p.bodies afterward either way (even a markSeen=true read's own bytes
// are worth keeping, for a LATER markSeen=false call -- a preview, or
// prefetchRead itself -- to find already warm).
func (p plugin) readRaw(ctx context.Context, account, mailbox, id string, markSeen bool) (string, error) {
	if raw, ok := p.bodies.get(account, mailbox, id); ok {
		if !markSeen {
			return raw, nil
		}
		if err := p.client.Flag(ctx, account, mailbox, true, []string{"seen"}, []string{id}); err == nil {
			p.cache.invalidate(account, mailbox)
			return raw, nil
		}
	}
	raw, err := p.client.Read(ctx, account, mailbox, id, markSeen)
	if err != nil {
		return "", err
	}
	if markSeen {
		p.cache.invalidate(account, mailbox)
	}
	p.bodies.set(account, mailbox, id, raw)
	return raw, nil
}

// prefetchReadItem is one message prefetchRead is asked to warm
// p.bodies for.
type prefetchReadItem struct {
	Account string `json:"account"`
	Mailbox string `json:"mailbox"`
	ID      string `json:"id"`
}

// prefetchReadConcurrency sizes p.prefetchSem (see its own doc comment
// on plugin): a fixed, small cap of its own, not
// goda_himalaya#max_concurrent_requests(): unlike mailboxViewMore (one
// call per source, each mattering to what the caller is actively
// waiting to show), this is pure, lower-priority background warming
// the Vim side never waits on, so it has no reason to share that
// knob's own tuning.
const prefetchReadConcurrency = 2

// prefetchBacklogLimit sizes p.prefetchBacklog: how many not-yet-
// started fetches can be accepted (queued behind prefetchSem's own
// 2-at-a-time cap) before a newly-asked-for id is simply dropped
// instead of queued. Without this, scrolling quickly through a long
// list -- each CursorMoved batch asking for a handful of ids never
// seen before -- would keep queueing one goroutine per id with no
// bound at all, most of them still waiting their turn long after the
// cursor has since moved on to ids they have nothing to do with. A
// generous size (several CursorMoved batches' worth) rather than a
// tight one: this only ever drops warming for ids past whatever is
// still queued, never anything already running, and a dropped id
// costs nothing worse than the cache miss it would have been anyway
// (readRaw falls back to a real fetch either way) -- there being no
// reason to make that trade any more aggressively than it has to be.
const prefetchBacklogLimit = 32

// prefetchRead starts a background fetch (readRaw, markSeen always
// false -- see its own doc comment for why this never marks anything
// seen) of every one of {items} (#{account, mailbox, id}) not already
// in p.bodies, discarding each result beyond caching it there: the
// whole point is to make a LATER markSeen=false call (a preview, most
// commonly) for one of these find it already warm, see
// goda_himalaya#prefetch_read() (Vim side) for who calls this and when
// -- never itself reported back to Vim, there being nothing for it to
// do with the result. Returns immediately (true), same as
// mailboxViewMore/listMore/searchAsync.
//
// Every fetch this starts draws from p.prefetchSem -- shared across
// every call to this handler, not a fresh semaphore per call -- since
// Vim sends one prefetchRead per CursorMoved batch (often just a
// single new id, e.g. holding `j` to scroll through a list), and a
// per-call cap alone would never bound how many overlapping calls'
// worth of fetches end up running at once. p.prefetchBacklog (see
// prefetchBacklogLimit) likewise bounds how many of these can be
// queued waiting for a prefetchSem slot, on top of that.
func (p plugin) prefetchRead(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var items []prefetchReadItem
	if err := sdk.DecodeArgs(params, &items); err != nil {
		return nil, err
	}
	go func() {
		var wg sync.WaitGroup
		for _, it := range items {
			if _, ok := p.bodies.get(it.Account, it.Mailbox, it.ID); ok {
				continue
			}
			select {
			case p.prefetchBacklog <- struct{}{}:
			default:
				continue
			}
			wg.Add(1)
			p.prefetchSem <- struct{}{}
			go func(it prefetchReadItem) {
				defer wg.Done()
				defer func() { <-p.prefetchSem }()
				defer func() { <-p.prefetchBacklog }()
				// p.bg, not ctx: this is background warming outliving
				// this request/response round trip, which has already
				// finished by the time any of these actually land (same
				// reasoning as warmInboxes/indexMailbox using it).
				p.readRaw(p.bg, it.Account, it.Mailbox, it.ID, false)
			}(it)
		}
		wg.Wait()
	}()
	return true, nil
}

func (p plugin) read(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	var markSeen bool
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id, &markSeen); err != nil {
		return nil, err
	}
	return p.readRaw(ctx, account, mailbox, id, markSeen)
}

// readable is message id rendered for reading (see Readable): the same
// raw bytes goda_himalaya#read() returns, parsed down to headers/body/
// attachments a person cares about.
func (p plugin) readable(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	var markSeen bool
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id, &markSeen); err != nil {
		return nil, err
	}
	raw, err := p.readRaw(ctx, account, mailbox, id, markSeen)
	if err != nil {
		return nil, err
	}
	msg, err := readable(raw)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(msg)
}

// html is message id's own text/html part, verbatim (unlike readable(),
// never stripped to text) -- "" when it has none, not an error, for
// goda_himalaya#envelope#open_in_browser_current() et al. to save to a
// temp file and hand to the system's own browser. markSeen
// defaults to false Vim-side (see goda_himalaya#html()): viewing an HTML
// render is not, on its own, "reading" the message the way opening the
// read buffer is.
func (p plugin) html(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	var markSeen bool
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id, &markSeen); err != nil {
		return nil, err
	}
	raw, err := p.readRaw(ctx, account, mailbox, id, markSeen)
	if err != nil {
		return nil, err
	}
	msg, err := readableHTML(raw)
	if err != nil {
		return nil, err
	}
	return msg, nil
}

// downloadAttachments saves message id's own attachments (all of them
// when attachmentIDs is empty) to dir (himalaya's own configured
// downloads-dir when empty), returning how many were saved.
func (p plugin) downloadAttachments(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	var attachmentIDs []string
	var dir string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id, &attachmentIDs, &dir); err != nil {
		return nil, err
	}
	n, err := p.client.DownloadAttachments(ctx, account, mailbox, id, attachmentIDs, dir)
	if err != nil {
		return nil, err
	}
	return n, nil
}

// matchEnvelopesResult is matchEnvelopes' own wire shape: Matches is
// findMatches' first return value verbatim; IndexError is its second
// (see findMatches' own doc comment on it) -- non-empty only when the
// full-text index itself could not be reached for at least one
// (account, mailbox) pair, never for one it simply had nothing for.
type matchEnvelopesResult struct {
	Matches    []MatchedEnvelope `json:"matches"`
	IndexError string            `json:"indexError"`
}

// matchEnvelopes ranks envelopes against query for the finder, each
// result carrying where a subject/sender match fell (for highlighting);
// see findMatches. global defaults to false when the caller omits it.
func (p plugin) matchEnvelopes(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var envelopes []UnifiedEnvelope
	var query string
	var global bool
	if err := sdk.DecodeArgs(params, &envelopes, &query, sdk.Optional(&global)); err != nil {
		return nil, err
	}
	matches, indexErr := findMatches(envelopes, query, global, p.fulltext)
	return sdk.Generic(matchEnvelopesResult{Matches: matches, IndexError: indexErr})
}

func (p plugin) composeDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account string
	if err := sdk.DecodeArgs(params, &account); err != nil {
		return nil, err
	}
	draft, err := p.client.ComposeDraft(ctx, account)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(draft)
}

func (p plugin) replyDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id); err != nil {
		return nil, err
	}
	draft, err := p.client.ReplyDraft(ctx, account, mailbox, id)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(draft)
}

func (p plugin) forwardDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox, id string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &id); err != nil {
		return nil, err
	}
	draft, err := p.client.ForwardDraft(ctx, account, mailbox, id)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(draft)
}

// formatDraft renders a draft (as composeDraft/replyDraft/forwardDraft
// return it) into compose-buffer lines; see draft.go.
func (p plugin) formatDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var draft himalayacli.DraftFields
	if err := sdk.DecodeArgs(params, &draft); err != nil {
		return nil, err
	}
	return sdk.Generic(formatDraft(draft))
}

// parseDraft reads compose-buffer lines back into the fields send takes;
// see draft.go.
func (p plugin) parseDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var lines []string
	if err := sdk.DecodeArgs(params, &lines); err != nil {
		return nil, err
	}
	edit, err := parseDraft(lines)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(edit)
}

func (p plugin) send(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var draft himalayacli.DraftSend
	if err := sdk.DecodeArgs(params, &draft); err != nil {
		return nil, err
	}
	if err := p.client.SendDraft(ctx, draft); err != nil {
		return nil, err
	}
	// A reply's source likely just gained the "answered" flag, and a copy
	// may have landed in whichever mailbox save-copy names (which only
	// himalaya's config knows): drop the whole account's cache.
	p.cache.invalidateAccount(draft.Account)
	return true, nil
}

func (p plugin) saveDraft(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var draft himalayacli.DraftSend
	if err := sdk.DecodeArgs(params, &draft); err != nil {
		return nil, err
	}
	if err := p.client.SaveDraft(ctx, draft); err != nil {
		return nil, err
	}
	// The new draft landed in this account's own Drafts mailbox, whose
	// own cache (if the user has it open anywhere) is now stale.
	p.cache.invalidateAccount(draft.Account)
	return true, nil
}

func (p plugin) flag(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	var add bool
	var flags, ids []string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &add, &flags, &ids); err != nil {
		return nil, err
	}
	if err := p.client.Flag(ctx, account, mailbox, add, flags, ids); err != nil {
		return nil, err
	}
	p.cache.invalidate(account, mailbox)
	return true, nil
}

func (p plugin) move(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, from, to string
	var ids []string
	if err := sdk.DecodeArgs(params, &account, &from, &to, &ids); err != nil {
		return nil, err
	}
	if err := p.client.Move(ctx, account, from, to, ids); err != nil {
		return nil, err
	}
	p.cache.invalidate(account, from)
	p.cache.invalidate(account, to)
	return true, nil
}

func (p plugin) copy(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, from, to string
	var ids []string
	if err := sdk.DecodeArgs(params, &account, &from, &to, &ids); err != nil {
		return nil, err
	}
	if err := p.client.Copy(ctx, account, from, to, ids); err != nil {
		return nil, err
	}
	p.cache.invalidate(account, to)
	return true, nil
}

func (p plugin) delete(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	var ids []string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &ids); err != nil {
		return nil, err
	}
	if err := p.client.Delete(ctx, account, mailbox, ids); err != nil {
		return nil, err
	}
	p.cache.invalidate(account, mailbox)
	return true, nil
}

// fulltextIndexDir sets where the full-text index itself is stored (see
// index_dir in goda_himalaya#config(), fulltext.Store.SetBaseDir); picking a
// default is left to the Vim side (its own cache dir), not this one.
// goda_himalaya#config() sends this synchronously, before scheduling
// anything that would touch the index, every time it runs.
func (p plugin) fulltextIndexDir(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var dir string
	if err := sdk.DecodeArgs(params, &dir); err != nil {
		return nil, err
	}
	p.fulltext.SetBaseDir(dir)
	return true, nil
}

// indexMailboxConcurrency sizes p.indexMailboxSem (see its own doc
// comment on plugin): a fixed, small cap of its own, not
// goda_himalaya#max_concurrent_requests(), for the same reason
// prefetchReadConcurrency is not either -- this is background
// indexing auto_index starts on its own, never something the Vim
// side is actively waiting on the result of.
const indexMailboxConcurrency = 2

// fulltextIndex starts (or no-ops if already running) a background
// full-text indexing pass over mailbox, via indexMailbox, once a slot
// in p.indexMailboxSem actually opens up (see indexMailboxConcurrency)
// -- never more than that many running at once, PLUGIN-WIDE. Returns
// immediately regardless: the handler itself must not block on the
// pass (which may run for minutes, longer still queued behind other
// mailboxes' own passes), since a notification's handler holds up
// every notification sent after it until it returns.
func (p plugin) fulltextIndex(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	if err := sdk.DecodeArgs(params, &account, &mailbox); err != nil {
		return nil, err
	}
	if !p.fulltext.TryStart(account, mailbox) {
		return false, nil
	}
	go func() {
		p.indexMailboxSem <- struct{}{}
		defer func() { <-p.indexMailboxSem }()
		indexMailbox(p.bg, p.client, p.fulltext, account, mailbox)
	}()
	return true, nil
}

func (p plugin) fulltextStatus(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	if err := sdk.DecodeArgs(params, &account, &mailbox); err != nil {
		return nil, err
	}
	return sdk.Generic(p.fulltext.GetStatus(account, mailbox))
}

func (p plugin) fulltextSearch(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, query string
	if err := sdk.DecodeArgs(params, &account, &query); err != nil {
		return nil, err
	}
	results, err := p.fulltext.Search(account, query, 50)
	if err != nil {
		return nil, err
	}
	return sdk.Generic(results)
}

// fulltextRemove removes ids from account/mailbox's full-text index (see
// auto_index in goda_himalaya#config()), in the background: a handful of
// bleve deletes should not hold up the delete the caller already
// completed.
func (p plugin) fulltextRemove(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, mailbox string
	var ids []string
	if err := sdk.DecodeArgs(params, &account, &mailbox, &ids); err != nil {
		return nil, err
	}
	go func() {
		for _, id := range ids {
			p.fulltext.Delete(account, mailbox, id)
		}
	}()
	return true, nil
}

// fulltextReindexMoved updates account's full-text index after ids
// moved from {from} to {to} (see auto_index in goda_himalaya#config(), and
// reindexMoved), in the background, same as fulltextIndex.
func (p plugin) fulltextReindexMoved(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var account, from, to string
	var ids []string
	if err := sdk.DecodeArgs(params, &account, &from, &to, &ids); err != nil {
		return nil, err
	}
	go reindexMoved(p.bg, p.client, p.fulltext, account, from, to, ids)
	return true, nil
}

func main() { host.Main(newPlugin()) }
