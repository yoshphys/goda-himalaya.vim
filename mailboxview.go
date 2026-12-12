package main

import (
	"context"
	"strings"

	"github.com/Shougo/goda.vim/sdk"
)

// mailboxSourcesKey identifies {sources} for cancelGroup: two calls
// with the same sources (in the same order, as a single registered
// mailbox view's own sources always are) are the same view, regardless
// of {pages}/{refresh}.
func mailboxSourcesKey(sources []MailboxSource) string {
	parts := make([]string, len(sources))
	for i, s := range sources {
		parts[i] = s.Account + "\x00" + s.Mailbox + "\x00" + s.Query
	}
	return strings.Join(parts, "\x01")
}

// mailboxViewMoreResult is what mailboxViewMore's background fetch pushes
// back via sdk.Host.Notify once it finishes: either the full, newly
// re-merged list of envelopes (see mergeSources; always the whole thing,
// not just the newly added page, since merging across sources can
// interleave older/newer rows from different sources in either
// direction), or Error, non-empty, on failure. An empty (nil) Envelopes
// with no Error is a legitimate "no more data" answer, not a failure.
// Exhausted is mergeSources' own second return value verbatim: true
// once every one of {sources} is known to have nothing more past what
// Envelopes already holds, so the Vim side can skip even trying a
// load-more for this view until its next full reload.
type mailboxViewMoreResult struct {
	Envelopes []UnifiedEnvelope `json:"envelopes"`
	Error     string            `json:"error"`
	Exhausted bool              `json:"exhausted"`
}

// mailboxViewMore starts a background fetch of {sources}' first {pages}
// pages (the caller having already incremented {pages} past what it
// already has, for a "load more"; the same {pages} as before, for a
// plain reload), bypassing the cache for every non-empty-query source
// (never cached in the first place) and, with {refresh}, for every
// plain-listing one too, then returns immediately (true) without
// waiting for it. {token} is never interpreted here, only carried back
// verbatim to whichever Vim function {callback} names, alongside the
// result, once the fetch finishes -- Vim's own job to recognize (or
// discard, as stale) by whatever shape it gave {token} in the first
// place. {limit} (optional, default 1) caps how many of {sources} ever
// fetch concurrently -- goda_himalaya#max_concurrent_requests() Vim-side;
// see mergeSources. {pageSize} (optional, default 0:
// mergeSources' own defaultMailboxPageSize) is, together with {pages},
// the target the merged result is guaranteed correct down to -- see
// mergeSources' own doc comment, including for Exhausted above.
//
// The only way Vim ever fetches a registered mailbox's own merged
// view, initial open included: mergeSources can run as long as any one
// of its sources' own himalaya call does (a Query'd source is an
// uncached search, see sourcePage, with no bound on how long it takes
// against a slow backend), so nothing here ever blocks the request/
// response round trip itself.
//
// Keyed (see cancelGroup, mailboxSourcesKey) by {sources}: this is the
// only RPC a registered mailbox's own open/reload/load-more all share
// (see above), so a second call for the same sources -- most notably a
// reload superseding an in-flight load-more, see goda-himalaya-mailbox's own
// H1 -- cancels the first one's still-running fetch outright instead of
// leaving it to run to completion for an answer Vim has already
// discarded as stale.
func (p plugin) mailboxViewMore(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var sources []MailboxSource
	var pages int
	var refresh bool
	var limit int
	var pageSize int
	if err := sdk.DecodeArgs(params, &callback, &token, &sources, &pages,
		sdk.Optional(&refresh), sdk.Optional(&limit), sdk.Optional(&pageSize)); err != nil {
		return nil, err
	}
	reqCtx, done := p.cancels.start(p.bg, "mailboxView\x00"+mailboxSourcesKey(sources))
	go func() {
		defer done()
		envelopes, exhausted, errMsg := p.mergeSources(reqCtx, sources, pages, pageSize, refresh, limit)
		if reqCtx.Err() != nil {
			return // superseded; Vim has already moved on
		}
		// p.bg, not reqCtx: reqCtx belongs to this request/response round
		// trip, which has already finished by the time this goroutine
		// gets here (same reasoning as warmInboxes/indexMailbox using it).
		h.Notify(p.bg, callback, token, mailboxViewMoreResult{Envelopes: envelopes, Error: errMsg, Exhausted: exhausted})
	}()
	return true, nil
}
