package main

import (
	"context"
	"strings"

	"github.com/Shougo/goda.vim/sdk"
)

// bundleSourcesKey identifies {sources} for cancelGroup: two calls
// with the same sources (in the same order, as a single bundle's own
// sources always are) are the same view, regardless
// of {pages}/{refresh}.
func bundleSourcesKey(sources []BundleSource) string {
	parts := make([]string, len(sources))
	for i, s := range sources {
		parts[i] = s.Account + "\x00" + s.Mailbox + "\x00" + s.Query
	}
	return strings.Join(parts, "\x01")
}

// bundleMoreResult is what bundleMore's background fetch pushes
// back via sdk.Host.Notify once it finishes: either the full, newly
// re-merged list of envelopes (see mergeSources; always the whole thing,
// not just the newly added page, since merging across sources can
// interleave older/newer rows from different sources in either
// direction), or Error, non-empty, on failure. An empty (nil) Envelopes
// with no Error is a legitimate "no more data" answer, not a failure.
// Exhausted is mergeSources' own second return value verbatim: true
// once every one of {sources} is known to have nothing more past what
// Envelopes already holds, so the Vim side can skip even trying a
// load-more for this view until its next full reload. Failed and
// FailedNames are mergeSources' own third and fourth return values: every
// source that errored, whose rows Envelopes lacks or cuts short, by index
// and by name (spelled as bundleNewResult's own Failed is). Stalled is
// mergeSources' own sixth return value: true when a load-more could bring
// in nothing until one of those failed sources answers again, so the Vim
// side holds its load-more off for a while instead of asking again on
// every cursor movement. Unlike Exhausted it does not last: the next
// answer that has it false lifts it.
type bundleMoreResult struct {
	Envelopes   []UnifiedEnvelope `json:"envelopes"`
	Error       string            `json:"error"`
	Exhausted   bool              `json:"exhausted"`
	Failed      []int             `json:"failed"`
	FailedNames []string          `json:"failedNames"`
	Stalled     bool              `json:"stalled"`
}

// timedOutMoreResult is bundleMore's answer for a fetch that ran out of
// its {timeout} seconds: an error, and no rows. Its lists are empty, not
// nil, so that they reach Vim as Lists like any other answer's.
func timedOutMoreResult(timeout int) bundleMoreResult {
	return bundleMoreResult{Error: timeoutError(timeout).Error(), Failed: []int{}, FailedNames: []string{}}
}

// bundleMore starts a background fetch of {sources}' first {pages}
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
// The only way Vim ever fetches a bundle's own merged
// view, initial open included: mergeSources can run as long as any one
// of its sources' own himalaya call does (a Query'd source is an
// uncached search, see sourcePage, with no bound on how long it takes
// against a slow backend), so nothing here ever blocks the request/
// response round trip itself.
//
// Keyed (see cancelGroup, bundleSourcesKey) by {sources}: this is the
// only RPC a bundle's own open/reload/load-more all share
// (see above), so a second call for the same sources -- most notably a
// reload superseding an in-flight load-more, see goda-himalaya-bundle's own
// H1 -- cancels the first one's still-running fetch outright instead of
// leaving it to run to completion for an answer Vim has already
// discarded as stale.
func (p plugin) bundleMore(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var sources []BundleSource
	var pages int
	var refresh bool
	var limit int
	var pageSize int
	var timeout int
	if err := sdk.DecodeArgs(params, &callback, &token, &sources, &pages,
		sdk.Optional(&refresh), sdk.Optional(&limit), sdk.Optional(&pageSize),
		sdk.Optional(&timeout)); err != nil {
		return nil, err
	}
	reqCtx, done := p.cancels.start(p.bg, "bundle\x00"+bundleSourcesKey(sources))
	go func() {
		defer done()
		// {timeout} (seconds, 0 for none) bounds the fetch on its own, apart
		// from reqCtx: running out of time is an answer Vim still wants,
		// being superseded is not.
		runCtx, cancel := withTimeout(reqCtx, timeout)
		defer cancel()
		envelopes, exhausted, failed, failedNames, errMsg, stalled := p.mergeSources(runCtx, sources, pages, pageSize, refresh, limit)
		if reqCtx.Err() != nil {
			return // superseded; Vim has already moved on
		}
		result := bundleMoreResult{Envelopes: envelopes, Error: errMsg, Exhausted: exhausted,
			Failed: failed, FailedNames: failedNames, Stalled: stalled}
		if timedOut(runCtx) {
			result = timedOutMoreResult(timeout)
		}
		// p.bg, not reqCtx: reqCtx belongs to this request/response round
		// trip, which has already finished by the time this goroutine
		// gets here (same reasoning as warmInboxes/indexMailbox using it).
		h.Notify(p.bg, callback, token, result)
	}()
	return true, nil
}

// bundleNewResult is what bundleNew's background fetch pushes
// back: Envelopes is only what ARRIVED above what the caller said it
// holds, merged newest-first across sources, for the caller to prepend --
// not a re-merged whole list the way bundleMoreResult carries one.
// Unbounded names every source whose boundary could not be found within
// the page budget (nothing held for it yet, its newest rows all gone from
// those pages); any entry there means the
// arrivals cannot be bounded, and the caller should refresh the whole
// view instead of prepending a set that would leave a gap behind it.
type bundleNewResult struct {
	Envelopes []UnifiedEnvelope `json:"envelopes"`
	Error     string            `json:"error"`
	Unbounded []string          `json:"unbounded"`
	// Failed names every source whose own fetch errored rather than
	// answering -- including one whose mailbox could not be resolved at
	// all. Such a source is NOT in Unbounded: the caller's own rows from it
	// stay valid and its boundary has not moved, so the next fetch picks
	// its arrivals up. Reported so that it is not silently read as "no new
	// mail" for that source.
	Failed []string `json:"failed"`
}

// bundleNew starts a background fetch of whatever arrived above the
// rows {held} says the caller already has, per source (see fetchNewSince),
// and pushes the result to {callback} with {token}. {held} is a list
// PARALLEL TO {sources}: {held}[i] is source i's own held ids, newest
// first, and only the newest few matter, so a caller need not send the
// whole list. By index rather than by (account, mailbox), because two
// sources may share a mailbox and must not share a boundary.
// {complete} says that list holds everything its sources have rather than
// only their newest slice, which is what lets a source with nothing held be
// bounded at all (see fetchNewSince). {since} is the Date of the OLDEST row
// that list holds, which is how far down a QUERY source is re-evaluated
// when the list is not complete (see fetchNewQuery). {maxPages} bounds the
// walk per source, {limit} how many sources are fetched at once.
//
// Shares goda-himalaya's own per-view cancellation key with
// bundleMore, so starting either supersedes the other: both rewrite
// the same buffer's own rows, and the loser landing afterwards would apply
// over a list it was never computed against.
func (p plugin) bundleNew(ctx context.Context, h sdk.Host, params []any) (any, error) {
	var callback string
	var token any
	var sources []BundleSource
	var held [][]string
	var complete bool
	var since string
	var maxPages int
	var limit int
	var timeout int
	if err := sdk.DecodeArgs(params, &callback, &token, &sources, &held, &complete, &since, &maxPages,
		sdk.Optional(&limit), sdk.Optional(&timeout)); err != nil {
		return nil, err
	}
	reqCtx, done := p.cancels.start(p.bg, "bundle\x00"+bundleSourcesKey(sources))
	go func() {
		defer done()
		// See bundleMore for {timeout}.
		runCtx, cancel := withTimeout(reqCtx, timeout)
		defer cancel()
		envelopes, unbounded, failed, errMsg := p.fetchNewSince(runCtx, sources, held, complete, since, maxPages, limit)
		if reqCtx.Err() != nil {
			return // superseded; Vim has already moved on
		}
		if timedOut(runCtx) {
			envelopes, unbounded, failed, errMsg = nil, nil, nil, timeoutError(timeout).Error()
		}
		// p.bg, not reqCtx: that one belongs to this request/response round
		// trip, already over by the time this goroutine gets here (the same
		// reasoning as bundleMore's own notify).
		h.Notify(p.bg, callback, token, bundleNewResult{
			Envelopes: envelopes, Error: errMsg, Unbounded: unbounded, Failed: failed})
	}()
	return true, nil
}
