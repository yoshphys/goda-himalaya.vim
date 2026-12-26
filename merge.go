package main

import (
	"context"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// UnifiedEnvelope is one source's envelope, as mergeSources merges them:
// himalayacli.Envelope plus which account/mailbox it came from. A plain
// goda_himalaya#list() envelope never needs this (the envelope-list buffer
// already has one account/mailbox for all of them); a view spanning
// several sources does.
type UnifiedEnvelope struct {
	himalayacli.Envelope
	Account string `json:"account"`
	Mailbox string `json:"mailbox"`
	// Source is which of the caller's own {sources} this row came from, by
	// index. Account/Mailbox cannot stand in for it: two sources may share
	// a mailbox (a plain listing and a query over it, or two queries), and
	// telling them apart is what lets the Vim side hold a boundary per
	// source rather than per mailbox.
	Source int `json:"source"`
	// At is Date as unix seconds, 0 when it has none or it does not parse.
	// Carried so the Vim side can merge newly-arrived rows into a list it
	// already holds by date, instead of assuming they all belong on top.
	At int64 `json:"at"`
}

// msgKey identifies a message itself, across the sources that match it.
type msgKey struct{ account, mailbox, id string }

// unified is {e} as it belongs to source {i} of {st}.
func unified(e himalayacli.Envelope, st *sourceState, i int) UnifiedEnvelope {
	at := int64(0)
	if t := envelopeTime(e.Date); !t.IsZero() {
		at = t.Unix()
	}
	return UnifiedEnvelope{Envelope: e, Account: st.src.Account, Mailbox: st.mailbox,
		Source: i, At: at}
}

// BundleSource is one (account, mailbox, query) a bundle
// (see bundle.go) merges in: Mailbox empty resolves to that
// account's own inbox (by role, see inboxMailboxName), Query empty is a
// plain listing (Envelopes, cached) rather than a search (Search,
// uncached -- the query language itself is himalaya's own, see
// `himalaya envelope search --help`; this plugin applies no filtering
// of its own on top). PageSize (<= 0: himalaya's own configured
// default) is resolved Vim-side, once per source, always to this
// source's own account's own goda_himalaya#account_page_size() (see
// autoload/goda_himalaya/bundle.vim) -- the per-request fetch granularity
// mergeSources samples/verifies this one source with. It is NOT how
// many of this source's own envelopes end up in the merged result:
// that is mergeSources' own {pageSize} parameter below, a single
// target for the WHOLE merged view, unrelated to any one source's own
// page size.
//
// CallTimeout (seconds; <= 0: sourceCallTimeout) is how long each
// himalaya process run for this source may take, resolved Vim-side the
// same way, to this source's account's
// goda_himalaya#account_call_timeout() -- see sourceBound.
type BundleSource struct {
	Account     string `json:"account"`
	Mailbox     string `json:"mailbox"`
	Query       string `json:"query"`
	PageSize    int    `json:"page_size"`
	CallTimeout int    `json:"call_timeout"`
}

// defaultMailboxPageSize is mergeSources' own {pageSize} when the
// caller passes <= 0 (goda_himalaya#bundle#open()'s own bundles
// spec had no "page_size" of its own): matches himalaya's own
// documented hard fallback (`himalaya envelope search --help`: "25 is
// the hard fallback"), for the same reason -- some concrete, positive
// target is unconditionally required by the algorithm below (unlike a
// single source's own {PageSize}, 0 cannot simply mean "let himalaya's
// own config.toml decide": there is no single himalaya call this
// value is ever handed to directly).
const defaultMailboxPageSize = 25

// sourceCallTimeout is how long one himalaya process run for one source
// of a bundle may take before that source is given up on for the fetch
// it belongs to, unless the source says otherwise (BundleSource's
// CallTimeout; see sourceBound and sourceCtx).
//
// A bundle's fetch waits for every source of a wave before it moves on,
// so without a bound of its own one source that never answers -- a
// server that accepts the connection and then says nothing, typically
// one down for maintenance -- holds back the rows every other source
// has already delivered, for as long as himalaya itself takes to give
// up; and should the whole fetch have a time limit (bundleMore's own
// {timeout}), that runs out first and throws those rows away with it.
// Thirty seconds is far longer than a healthy server takes for one page
// or one search, and well inside the 120 seconds an automatic fetch is
// given.
//
// The bound is on each process, not on each page: a page or a search is
// the listing itself and then one read for every message of it that has
// no date (himalayacli.Client.fillMissingDates), each a process with the
// bound to itself. A server that is slow but answers is therefore never
// given up on for how many such messages a page has, while one that has
// stopped answering is given up on at the first process it leaves
// without an answer -- and a page cut short among its reads fails as a
// whole rather than answering with dates missing. What bounds a whole
// page, and the whole fetch, is the fetch's own time limit.
const sourceCallTimeout = 30 * time.Second

// sourceBound is how long one himalaya process run for {src} may take:
// its CallTimeout seconds when it names any, else sourceCallTimeout --
// or, in its place, p.sourceTimeout where a test has set that.
func (p plugin) sourceBound(src BundleSource) time.Duration {
	if src.CallTimeout > 0 {
		return time.Duration(src.CallTimeout) * time.Second
	}
	if p.sourceTimeout > 0 {
		return p.sourceTimeout
	}
	return sourceCallTimeout
}

// sourceCtx is {ctx} for the himalaya calls made for {src}, one source
// of a bundle: every process they start is bounded to p.sourceBound(src)
// (himalayacli.WithCallTimeout). Past that the process is killed and its
// call fails saying that no answer came in time, rather than how the
// process died. The source then fails the way it does on any other
// error, alone: the rest of the bundle's sources are unaffected.
//
// {ctx} ending for a reason of its own -- the fetch superseded, or its
// overall time limit passed -- is left as it is, and so is the error a
// call then fails with: the caller is about to drop the whole answer,
// not report one source.
func (p plugin) sourceCtx(ctx context.Context, src BundleSource) context.Context {
	return himalayacli.WithCallTimeout(ctx, p.sourceBound(src))
}

// sourceState is mergeSources' own working state for one BundleSource,
// carried across however many rounds it takes to either confirm this
// source's own contribution is complete down to the final threshold,
// or exhaust it outright. items is this source's own CURRENT
// contribution to the merged result -- round 2 (verifySources)
// replaces it wholesale rather than appending to it, see verifySources'
// own doc comment for why.
type sourceState struct {
	src BundleSource
	// index is this source's own position in the caller's {sources}, which
	// travels onto every row it contributes (UnifiedEnvelope.Source).
	index   int
	mailbox string // resolved (see inboxMailboxName); "" if it could not be
	items   []UnifiedEnvelope
	// nextPage is round 1's own next plain-listing page to fetch.
	nextPage int
	// exhausted is true once round 1 ran dry (a page came back empty
	// or erroring) OR this source's own mailbox could not even be
	// resolved -- either way, mergeSources never looks past this for
	// such a source, round 2 included.
	exhausted bool
	// failed is true once a genuine ERROR (a himalaya call itself
	// failing, or the mailbox not resolving) has affected this
	// source, never for a plain empty page -- see genuinelyExhausted
	// for why this distinction matters: {items} being "already
	// everything there is" is only true for the latter. Usually set
	// alongside {exhausted} true too (resolveMailboxes/fetchRound1Wave:
	// either way, this source is done for THIS call), but NOT always
	// -- verifySources sets it alone, on a non-exhausted source whose
	// own round-2 drain errored partway through, leaving {items}
	// exactly as round 1 left it (not provably complete, but not
	// corrupted either).
	failed bool
	// errMsg is the error that set {failed}, if any (resolveMailboxes'
	// own p.client.Mailboxes call, or fetchRound1Wave's own
	// p.sourcePage call -- never set by verifySources: that path always
	// leaves this source with a non-empty, merely-unverified {items}
	// from round 1, never the empty-handed total failure mergeError
	// looks for). Account/mailbox-identified text for mergeError to
	// join, not meant to be shown alone.
	errMsg string
}

// mergeSources merges every one of {sources} into a single, newest-
// first list, long enough to safely display {pages} (at least 1) of
// {pageSize} (<= 0: defaultMailboxPageSize) envelopes each -- i.e. the
// {pages}*{pageSize}-th newest envelope across EVERY one of {sources}
// combined is guaranteed correct, not merely "whatever a fixed-size
// sample from each source happened to contain" (see this repository's
// own design discussion: naively unioning each source's own top-N can
// omit a real message that in truth outranks some of what got kept, if
// a source had more hidden just past its own sampled page -- a dense,
// recently-active source sitting behind a quiet one is exactly the
// case that silently drops mail).
//
// This runs in two rounds:
//
// Round 1 (fetchRound1Wave, cheap, cached the same as
// goda_himalaya#list() itself for a plain-listing source): grows every
// source's own sample by one more page at a time, concurrently (at
// most {limit}, at least 1, of them at once -- same knob as before,
// goda_himalaya#max_concurrent_requests()), until the combined total
// reaches {pages}*{pageSize} or every source is exhausted. If every
// source exhausts before reaching that target, that total genuinely IS
// every message across every source: return it as is, round 2 never
// runs.
//
// Otherwise, this gives a provable threshold: the
// ({pages}*{pageSize})-th newest date among AT LEAST that many sampled
// envelopes (nthNewestDate) is a date for which at least that many
// envelopes, across all sources combined, are already known to be on
// or after it.
//
// Round 2 (verifySources) then settles every source that is not
// already provably complete down to that threshold (needsCompleteRefetch):
// himalaya's own query language (`after <date>`, see
// `himalaya envelope search --help`) gives the EXACT, complete answer
// for "every one of this source's own envelopes on or after
// {threshold}" in one go (margined back a full day first, since
// `after` only has day granularity) -- replacing that source's own
// round-1 sample outright, not appended to it (see verifySources' own
// doc comment). A source that round 1 already exhausted, or whose own
// round-1 sample already dipped below the margined threshold on its
// own, needs no such call: its own contribution is already known
// complete down to (or past) that point.
//
// Once every source is settled this way, the combined, exact set of
// every envelope on or after the margined threshold is guaranteed to
// hold at least {pages}*{pageSize} of them (round 1's own sample
// already proved that many exist on or after the UN-margined
// threshold, a subset of this), so its own newest
// {pages}*{pageSize} are provably the global top {pages}*{pageSize} --
// nothing excluded from this set can be newer than every one of them,
// by construction of the query itself.
//
// The second return value (genuinelyExhausted) is true once every one
// of {sources} is {exhausted} (see sourceState's own doc comment) AND
// none of them got there via a genuine error ({failed}) by the time
// this returns -- i.e. a LATER call with a bigger {pages} could not
// possibly find anything more, so the Vim side can skip its own next
// load-more outright (see bundleMoreResult) rather than starting
// one, only to have it come back and discover that itself one round
// trip later. Always safe to under-report (false when every source
// genuinely is exhausted, e.g. right after a {failed} one): the
// caller only ever uses this to SKIP a load-more that would otherwise
// have found nothing, never to skip one that might -- a transient
// error (a network blip at open time, say) must look like "still
// unknown" here, not "proven empty forever", or the Vim side would
// stop even trying again until an explicit reload.
//
// The third and fourth return values (failedSources) name every source
// that errored along the way, by index into {sources} and as
// "{account}/{mailbox}" (its mailbox resolved, spelled as fetchNewSince
// spells it): its rows are missing from the result, or cut short, though
// nothing says so otherwise. The caller can then tell its rows coming
// back later from mail that just arrived.
//
// The fifth return value (see mergeError) is non-empty only when
// EVERY one of {sources} failed outright, with nothing usable to show
// for any of them -- the one case worth telling the caller about
// explicitly, rather than letting it render as an unexplained empty
// list.
//
// The sixth return value (see stalledOnFailed) is true when a bigger
// {pages} could bring in nothing more until a failed source answers
// again: the caller's load-more is then pointless for now, though not
// for good, which is what the second return value alone cannot say.
func (p plugin) mergeSources(ctx context.Context, sources []BundleSource, pages int, pageSize int, refresh bool, limit int) ([]UnifiedEnvelope, bool, []int, []string, string, bool) {
	if pages < 1 {
		pages = 1
	}
	if pageSize <= 0 {
		pageSize = defaultMailboxPageSize
	}
	if limit < 1 {
		limit = 1
	}
	target := pages * pageSize

	states := make([]*sourceState, len(sources))
	for i, src := range sources {
		states[i] = &sourceState{src: src, index: i, nextPage: 1, mailbox: src.Mailbox}
	}
	p.resolveMailboxes(ctx, states, limit)
	for _, st := range states {
		if !st.exhausted && st.src.Query == "" && refresh {
			p.cache.invalidate(st.src.Account, st.mailbox)
		}
	}

	for {
		total := 0
		var pending []*sourceState
		for _, st := range states {
			total += len(st.items)
			if !st.exhausted {
				pending = append(pending, st)
			}
		}
		if total >= target || len(pending) == 0 {
			break
		}
		p.fetchRound1Wave(ctx, pending, limit)
	}

	all := collectItems(states)
	threshold, ok := nthNewestDate(all, target)
	if !ok {
		// Every source exhausted before reaching {target}: {all} is
		// everything there is, not merely a sample of it -- nothing
		// left to verify.
		sort.Stable(newByDateDesc(all))
		failed, names := failedSources(states)
		return all, genuinelyExhausted(states), failed, names, mergeError(states), stalledOnFailed(states, false)
	}

	marginThreshold := threshold.AddDate(0, 0, -1)
	var needsVerify []*sourceState
	for _, st := range states {
		if !st.exhausted && needsCompleteRefetch(st, marginThreshold) {
			needsVerify = append(needsVerify, st)
		}
	}
	p.verifySources(ctx, needsVerify, marginThreshold, limit)

	final := collectItems(states)
	sort.Stable(newByDateDesc(final))
	truncated := len(final) > target
	if truncated {
		final = final[:target]
	}
	// genuinelyExhausted(states) here is rarely true in practice (as
	// opposed to the !ok branch above, where it is the common case):
	// whichever source's own growing page is what pushed {total} past
	// {target} in the round-1 loop's LAST wave, by construction, is
	// NOT yet exhausted at that point (an exhausted source's own wave
	// never adds items) -- it simply never got another wave to prove
	// itself empty too, since the loop stops as soon as the target is
	// reached. That is fine today (always safe to under-report, see
	// this function's own doc comment above) -- but if a future change
	// ever makes that source eagerly exhaust itself too (e.g. "a short
	// final page implies there is nothing past it"), this MUST stay
	// correct with the len(final) > target TRUNCATION just above: a
	// source whose own later items got cut off by that truncation is
	// not actually exhausted from the caller's point of view, even if
	// sourceState itself thinks it is.
	failed, names := failedSources(states)
	return final, genuinelyExhausted(states), failed, names, mergeError(states), stalledOnFailed(states, truncated)
}

// name is {st}'s "{account}/{mailbox}" for messages, its mailbox as
// resolved -- "(inbox)" when it was left to the account's inbox and that
// could not be resolved.
func (st *sourceState) name() string {
	mailbox := st.mailbox
	if mailbox == "" {
		mailbox = "(inbox)"
	}
	return st.src.Account + "/" + mailbox
}

// failedSources is every one of {states} that is {failed}, in order: its
// index, and its "{account}/{mailbox}". Both empty (not nil, so they reach
// Vim as Lists) when none is.
func failedSources(states []*sourceState) ([]int, []string) {
	failed := []int{}
	names := []string{}
	for _, st := range states {
		if st.failed {
			failed = append(failed, st.index)
			names = append(names, st.name())
		}
	}
	return failed, names
}

// genuinelyExhausted reports whether every one of {states} is both
// {exhausted} and NOT {failed} -- see sourceState's own doc comment,
// and mergeSources' own doc comment on its second return value for
// why a source that merely errored out must never count toward "there
// is genuinely nothing left to find".
func genuinelyExhausted(states []*sourceState) bool {
	for _, st := range states {
		if !st.exhausted || st.failed {
			return false
		}
	}
	return true
}

// stalledOnFailed reports whether asking for more could bring in nothing
// until a source that failed answers again: at least one of {states} is
// {failed}, every one of them is {exhausted}, and nothing was cut off the
// merged result ({truncated}: rows past the target are still to be
// shown, so a bigger target does bring in more).
//
// A source that is not {exhausted} makes this false, whether it is
// healthy or {failed}: a bigger target has round 1 ask it for its next
// page. A healthy one with more to give does so however many others
// failed. So does one that failed only while being verified
// (verifySources sets {failed} alone): its listing answered, its rows
// are in the result, and its next page may well answer too. Should that
// page fail instead, the source is {exhausted} from then on and the
// answer after that says stalled; were it counted stalled already, a view
// whose source lists but cannot be searched would load one page per
// pause.
//
// Not the same as genuinelyExhausted, which a failed source always makes
// false: that one says "there is nothing more, for good", this one
// "there is nothing more to be had right now". False when no source
// failed, where genuinelyExhausted alone is the answer.
func stalledOnFailed(states []*sourceState, truncated bool) bool {
	if truncated {
		return false
	}
	anyFailed := false
	for _, st := range states {
		if !st.exhausted {
			return false
		}
		if st.failed {
			anyFailed = true
		}
	}
	return anyFailed
}

// mergeError reports what to put in bundleMoreResult's own
// {error}: non-empty ONLY when every single one of {states} ended up
// {failed} AND NOT ONE of them has any {items} to show either -- a
// source that failed partway through (fetchRound1Wave: page 1
// succeeded, page 2 then errored) still has real mail worth showing
// from before that, and one healthy source among several already
// makes the merged result legitimate, partial-but-real data, not a
// failure worth surfacing. This exists for the one case nothing at
// all came back usable, which would otherwise render as a silent,
// unexplained empty list (see bundleMoreResult's own doc
// comment). {errMsg}, not set by verifySources (see sourceState's own
// doc comment), is never missing here regardless: a {failed} source
// with zero items only ever got there via
// resolveMailboxes/fetchRound1Wave, both of which always set it
// alongside {failed} itself.
func mergeError(states []*sourceState) string {
	if len(states) == 0 {
		return ""
	}
	var msgs []string
	for _, st := range states {
		if !st.failed || len(st.items) > 0 {
			return ""
		}
		msgs = append(msgs, st.src.Account+"/"+st.src.Mailbox+": "+st.errMsg)
	}
	return strings.Join(msgs, "; ")
}

// resolveMailboxes resolves every one of {states}' own empty Mailbox
// (see BundleSource's own doc comment: "" asks for that account's own
// inbox) concurrently, at most {limit} at a time -- the same
// concurrency limit everything else in mergeSources gets, so a merged
// view whose sources are all named by account alone (no explicit
// {mailbox}) is not stuck resolving them one at a time. A source whose
// own mailbox cannot be resolved this way is marked {exhausted} with
// no items, left out rather than failing the whole merge (see
// mergeSources' own doc comment) -- additionally {failed} when that
// was because p.client.Mailboxes itself errored (a transient problem,
// e.g. the network), as opposed to the account genuinely having no
// inbox role at all (see genuinelyExhausted for why that distinction
// matters). A source that already names its own {mailbox} explicitly
// is left alone (its own {st.mailbox} already holds it, set by
// mergeSources before this runs). Each listing is bounded on its own
// (sourceCtx), so an account that never answers fails alone.
func (p plugin) resolveMailboxes(ctx context.Context, states []*sourceState, limit int) {
	sem := make(chan struct{}, limit)
	var wg sync.WaitGroup
	for _, st := range states {
		if st.mailbox != "" {
			continue
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(st *sourceState) {
			defer wg.Done()
			defer func() { <-sem }()
			mailboxes, err := p.client.Mailboxes(p.sourceCtx(ctx, st.src), st.src.Account)
			if err != nil {
				st.exhausted = true
				st.failed = true
				st.errMsg = err.Error()
				return
			}
			mailbox := inboxMailboxName(mailboxes)
			if mailbox == "" {
				st.exhausted = true
				return
			}
			st.mailbox = mailbox
		}(st)
	}
	wg.Wait()
}

// fetchRound1Wave fetches exactly one more plain-listing page
// (sourcePage, at that source's own PageSize) from every one of
// {pending} (none of them exhausted yet, by mergeSources' own
// bookkeeping), concurrently at most {limit} at a time, appending onto
// that source's own {items} and advancing its own {nextPage} -- or
// marking it {exhausted} the moment a page comes back empty (genuinely
// out of mail) or erroring (also marked {failed}: a transient problem,
// not proof there is nothing more -- see genuinelyExhausted). Each
// goroutine here only ever touches its own *sourceState, never another
// one's, so no mutex is needed for that part (p.cache locks itself
// internally; p.client shells out its own subprocess per call).
//
// The wave ends only once every source has answered, so every himalaya
// process of each page is bounded on its own (sourceCtx): a source that
// never answers is given up on, failed like any other that errors, and
// the others' rows go on to the caller instead of waiting on it.
func (p plugin) fetchRound1Wave(ctx context.Context, pending []*sourceState, limit int) {
	sem := make(chan struct{}, limit)
	var wg sync.WaitGroup
	for _, st := range pending {
		wg.Add(1)
		sem <- struct{}{}
		go func(st *sourceState) {
			defer wg.Done()
			defer func() { <-sem }()
			envelopes, err := p.sourcePage(p.sourceCtx(ctx, st.src), st.src, st.mailbox, st.nextPage)
			if err != nil {
				st.exhausted = true
				st.failed = true
				st.errMsg = err.Error()
				return
			}
			if len(envelopes) == 0 {
				st.exhausted = true
				return
			}
			st.nextPage++
			for _, e := range envelopes {
				st.items = append(st.items, unified(e, st, st.index))
			}
		}(st)
	}
	wg.Wait()
}

// verifySources settles round 2 for every one of {sources} (none
// exhausted, all flagged by needsCompleteRefetch as not yet provably
// complete down to {marginThreshold}): himalaya's own `after <date>`
// query (see mergeSources' own doc comment), combined with that
// source's own Query too when it has one (`(<query>) and after
// <date>`, himalaya's shared query language) -- fully drained across
// however many of ITS OWN pages it takes, an incomplete fetch here
// being exactly the same under-sampling bug this whole round exists to
// rule out, just at a smaller scale. The result REPLACES that source's
// own {items} outright (never appended): {items} already held
// everything down to {marginThreshold} from round 1 (that is exactly
// what made this source need verifying in the first place), so
// appending the two would double-count every one of those.
//
// A page erroring partway through this source's own drain (a
// transient network problem, say) must NOT replace {items} with
// whatever partial result had accumulated so far: that could easily
// be SHORTER than what round 1 already safely established (even, in
// the worst case, nothing at all, if page 1 itself errors), silently
// discarding real mail round 1 already knew about in favor of a
// now-incomplete round-2 attempt -- exactly the under-sampling bug
// this whole round exists to prevent, just reintroduced by its own
// failure path instead of by round 1's. {items} is left exactly as
// round 1 left it instead, and {failed} is set so nothing mistakes
// this source for genuinely, provably complete (see sourceState's own
// doc comment) -- the correctness guarantee mergeSources' own doc
// comment describes is only as strong as every source's own
// verification actually succeeding; one that failed falls back to
// "whatever round 1 safely found", not "nothing, or worse, wrong".
//
// Concurrency-limited the same way fetchRound1Wave is, but across
// {sources} only -- each one's own full drain runs sequentially within
// its own goroutine. Every himalaya process of a drain is bounded on its
// own (sourceCtx), for the reason fetchRound1Wave's are: a search that
// never answers fails that source's verification, as an error would.
func (p plugin) verifySources(ctx context.Context, sources []*sourceState, marginThreshold time.Time, limit int) {
	sem := make(chan struct{}, limit)
	var wg sync.WaitGroup
	for _, st := range sources {
		wg.Add(1)
		sem <- struct{}{}
		go func(st *sourceState) {
			defer wg.Done()
			defer func() { <-sem }()
			query := boundedQuery(st.src.Query, marginThreshold.Format("2006-01-02"))
			ctx := p.sourceCtx(ctx, st.src)
			verified, failed := drainSearch(func(page int) ([]himalayacli.Envelope, error) {
				return p.client.Search(ctx, st.src.Account, st.mailbox, query, page, st.src.PageSize)
			})
			if failed {
				st.failed = true
				return
			}
			st.items = make([]UnifiedEnvelope, len(verified))
			for i, e := range verified {
				st.items[i] = unified(e, st, st.index)
			}
		}(st)
	}
	wg.Wait()
}

// drainSearch fully drains {search} (page 1, 2, 3, ... -- verifySources'
// own binding of p.client.Search to one query/account/mailbox/pageSize,
// taken as a plain func so this stays pure and directly testable with
// no himalaya/p.client of its own needed) until a page comes back
// empty (genuinely done: returns everything gathered, failed=false)
// or erroring (returns nil, failed=true -- NEVER the partial slice
// gathered before the error, which verifySources' own doc comment
// explains the danger of: a caller that used it anyway could silently
// show less mail than an earlier, now-discarded round already knew
// for certain existed).
func drainSearch(search func(page int) ([]himalayacli.Envelope, error)) (verified []himalayacli.Envelope, failed bool) {
	v, failed, _ := drainSearchUpTo(search, 0)
	return v, failed
}

// drainSearchUpTo is drainSearch with a page budget: {maxPages} <= 0 means
// none (the historical behaviour), otherwise it stops after that many and
// says so through {truncated}. A caller that must know it saw EVERYTHING --
// fetchNewSince, which treats the end of a query's results as a boundary --
// cannot take a silent stop for an answer.
func drainSearchUpTo(search func(page int) ([]himalayacli.Envelope, error), maxPages int) (verified []himalayacli.Envelope, failed, truncated bool) {
	for page := 1; maxPages <= 0 || page <= maxPages; page++ {
		envelopes, err := search(page)
		if err != nil {
			return nil, true, false
		}
		if len(envelopes) == 0 {
			return verified, false, false
		}
		verified = append(verified, envelopes...)
	}
	return verified, false, true
}

// sourcePage is one (page) of {src} against {mailbox} (already resolved,
// never ""): the plain, cached per (account, mailbox, page, page_size)
// listing goda_himalaya#list() itself uses when {src} carries no query,
// else an uncached search (same as goda_himalaya#search()) -- a query's
// results depend on more than just (account, mailbox, page), so they do
// not fit that cache key. Either way, at {src.PageSize} (see
// BundleSource's own doc comment).
func (p plugin) sourcePage(ctx context.Context, src BundleSource, mailbox string, page int) ([]himalayacli.Envelope, error) {
	if src.Query == "" {
		// refresh always false: a refreshed source's own cache entries
		// for {mailbox} were already invalidated once, by mergeSources
		// above, before round 1's own page-by-page growth (which calls
		// this once per page) ever started -- passing the same refresh
		// through again here, per page, would just re-invalidate (and
		// so re-fetch) an already-fresh page 1 the moment page 2 asks
		// for it.
		return p.cachedEnvelopes(ctx, src.Account, mailbox, page, src.PageSize, false)
	}
	return p.client.Search(ctx, src.Account, mailbox, src.Query, page, src.PageSize)
}

// collectItems is every state's own {items}, concatenated -- never
// nil (see mergeSources' own returns below): encoding/json marshals a
// nil slice as JSON null, which decodes Vim-side as v:null rather than
// an empty List -- every Vim-side consumer (b:himalaya_envelopes)
// expects a List, even an empty one (get()/map()/len() on v:null raise
// E896).
func collectItems(states []*sourceState) []UnifiedEnvelope {
	out := []UnifiedEnvelope{}
	// Deduplicated by the message itself, not by source: two sources over
	// the same mailbox (a plain listing and a query over it, say) both
	// match the same message, and without this it is drawn twice. The
	// first source to claim it wins, so the row keeps a stable Source.
	seen := map[msgKey]bool{}
	for _, st := range states {
		for _, e := range st.items {
			k := msgKey{account: e.Account, mailbox: e.Mailbox, id: e.ID}
			if seen[k] {
				continue
			}
			seen[k] = true
			out = append(out, e)
		}
	}
	return out
}

// nthNewestDate is {items}' own n-th newest Date (1-based), or
// ok=false when {items} holds fewer than {n} of them. mergeSources'
// own way of picking a safe threshold: by construction, whenever ok is
// true, AT LEAST {n} of {items} are already known to be dated on or
// after whatever this returns -- {items} itself may be an incomplete
// sample of some larger whole, but that does not matter here, only
// that {n} of ITS OWN entries already clear this bar.
func nthNewestDate(items []UnifiedEnvelope, n int) (date time.Time, ok bool) {
	if n <= 0 || len(items) < n {
		return time.Time{}, false
	}
	dates := make([]time.Time, len(items))
	for i, e := range items {
		dates[i] = envelopeTime(e.Date)
	}
	sort.Slice(dates, func(i, j int) bool { return dates[i].After(dates[j]) })
	return dates[n-1], true
}

// needsCompleteRefetch is whether {st} (never exhausted; mergeSources
// never calls this for one that already is -- an exhausted source's
// {items} is already everything there is, period) must have its
// round-1 sample replaced by verifySources' own complete, exact fetch:
// false only once {st.items}' own oldest date has already dipped
// (strictly) below {marginThreshold} on its own -- himalaya lists
// newest first, so nothing {st} has left unfetched could possibly be
// newer than whatever it fetched last, meaning every one of ITS OWN
// envelopes on or after {marginThreshold} is already known to sit in
// {st.items}, with nothing from this source left to hide there.
func needsCompleteRefetch(st *sourceState, marginThreshold time.Time) bool {
	if len(st.items) == 0 {
		return true
	}
	oldest := envelopeTime(st.items[0].Date)
	for _, e := range st.items[1:] {
		if t := envelopeTime(e.Date); t.Before(oldest) {
			oldest = t
		}
	}
	return !oldest.Before(marginThreshold)
}

// byDateDesc sorts envelopes newest-first by their own precomputed
// Date; ties (including two envelopes sharing the exact same Date --
// routine now that verifySources' own `after <date>` margins back a
// full day, pulling in everything already sharing a calendar day with
// the threshold) are broken by (Account, Mailbox, ID), so the result
// is fully deterministic regardless of fetch order -- mergeSources can
// now rebuild {items} very differently from one reload/load-more to
// the next (round 1 sampling to a different depth, round 2 replacing
// some sources outright but not others), and a tie broken only by
// incidental fetch order could otherwise make a message flicker in or
// out of a merged view's own displayed boundary between one load and
// the next with no real data change at all. Swap keeps {dates} and
// {envelopes} permuted in lockstep so {dates[i]} always still
// describes {envelopes[i]} after sorting.
type byDateDesc struct {
	envelopes []UnifiedEnvelope
	dates     []time.Time
}

// newByDateDesc builds a byDateDesc over {envelopes}, parsing each
// one's own Date once up front rather than inside the comparator
// itself: sort.Stable's own comparator runs O(n log n) times, so
// parsing there would re-parse the same envelope's Date every time it
// is compared against another one, not just once overall.
func newByDateDesc(envelopes []UnifiedEnvelope) byDateDesc {
	dates := make([]time.Time, len(envelopes))
	for i, e := range envelopes {
		dates[i] = envelopeTime(e.Date)
	}
	return byDateDesc{envelopes: envelopes, dates: dates}
}

func (s byDateDesc) Len() int { return len(s.envelopes) }
func (s byDateDesc) Less(i, j int) bool {
	if !s.dates[i].Equal(s.dates[j]) {
		return s.dates[i].After(s.dates[j])
	}
	if s.envelopes[i].Account != s.envelopes[j].Account {
		return s.envelopes[i].Account < s.envelopes[j].Account
	}
	if s.envelopes[i].Mailbox != s.envelopes[j].Mailbox {
		return s.envelopes[i].Mailbox < s.envelopes[j].Mailbox
	}
	return s.envelopes[i].ID < s.envelopes[j].ID
}
func (s byDateDesc) Swap(i, j int) {
	s.envelopes[i], s.envelopes[j] = s.envelopes[j], s.envelopes[i]
	s.dates[i], s.dates[j] = s.dates[j], s.dates[i]
}

// inboxMailboxName is account's inbox mailbox name, by role first (what
// the backend itself calls "inbox"), then by the literal name "INBOX"
// IMAP servers conventionally use when the backend reports no role; ""
// if neither is found.
func inboxMailboxName(mailboxes []himalayacli.Mailbox) string {
	for _, m := range mailboxes {
		if strings.EqualFold(m.Role, "inbox") {
			return m.Name
		}
	}
	for _, m := range mailboxes {
		if strings.EqualFold(m.Name, "inbox") {
			return m.Name
		}
	}
	return ""
}

// envelopeTime parses an envelope's date (RFC 3339, as himalaya's own
// JSON gives it), or the zero time, sorting last, if it does not parse.
func envelopeTime(s string) time.Time {
	t, _ := time.Parse(time.RFC3339, s)
	return t
}

// fetchNewSince gathers whatever arrived since the caller's own list, per
// source, merged newest-first across all of them.
//
// A PLAIN source is paged forward from page 1 until it meets a row that
// {held} already lists for it, and only what sat ABOVE that row is
// gathered. A QUERY source is not paged at all but re-evaluated over the
// range the caller's list covers ({since}, see fetchNewQuery): its result
// set is a filter that messages enter at any date, so there is no "above"
// in it to walk to.
//
// The boundary is any held row rather than that source's newest one
// specifically: the list each source contributes to is an ordered prefix,
// so either stops in the same place, but a newest row another client
// deleted would otherwise never turn up and send this to {maxPages} for
// one missing message.
//
// A source whose boundary is not within {maxPages} pages is named in the
// second return value instead of guessed at: its arrivals cannot be
// bounded, so the caller refreshes everything rather than prepend
// something that would leave a gap.
//
// {complete} says the caller's list holds EVERYTHING its sources have, not
// just their newest slice. It is what makes a source bounded whenever no
// held row of it turns up at all -- because it held nothing to begin with,
// or because everything it held has stopped matching: either way, against
// a complete list whatever the source has now is above it. Against a
// truncated list neither case can be bounded, and both are reported.
//
// Plain-listing sources have their cached pages dropped first: new mail
// shifts every page boundary below it, so what is cached for them is
// exactly what must not be believed here.
//
// Every himalaya process of every page and every search is bounded on its
// own (sourceCtx), so a source that never answers is named in the third
// return value like any other that failed, and the others' arrivals are
// not held back by it.
func (p plugin) fetchNewSince(ctx context.Context, sources []BundleSource, held [][]string, complete bool, since string, maxPages, limit int) ([]UnifiedEnvelope, []string, []string, string) {
	if maxPages < 1 {
		maxPages = 1
	}
	if limit < 1 {
		limit = 1
	}
	states := make([]*sourceState, len(sources))
	for i, src := range sources {
		states[i] = &sourceState{src: src, index: i, nextPage: 1, mailbox: src.Mailbox}
	}
	p.resolveMailboxes(ctx, states, limit)
	for _, st := range states {
		if !st.exhausted && st.src.Query == "" {
			p.cache.invalidate(st.src.Account, st.mailbox)
		}
	}

	unbounded := make([]bool, len(states))
	sem := make(chan struct{}, limit)
	var wg sync.WaitGroup
	for i, st := range states {
		if st.exhausted {
			// Its mailbox did not even resolve. mergeSources leaves such a
			// source out of the merge entirely, so the caller's own list has
			// no rows from it either and there is nothing it could be
			// missing -- NOT a reason to make the caller refresh everything.
			// resolveMailboxes has recorded why, and mergeError reports it.
			continue
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(i int, st *sourceState) {
			defer wg.Done()
			defer func() { <-sem }()
			ctx := p.sourceCtx(ctx, st.src)
			if st.src.Query != "" {
				// A query's result set is a FILTER, which messages enter and
				// leave at any date -- a message marked unread again from
				// another client rejoins a `not flag seen` source wherever
				// its own Date: puts it, not at the top. Walking pages until
				// a held row turns up cannot see that: the new match is
				// BELOW the boundary. So a query source is not walked at
				// all. It is re-evaluated over the range the caller's own
				// list covers, and everything it answers with is handed
				// back for the caller to difference against what it holds.
				if !p.fetchNewQuery(ctx, st, since, complete, maxPages) {
					unbounded[i] = true
				}
				return
			}
			ids := map[string]bool{}
			if i < len(held) {
				for _, id := range held[i] {
					ids[id] = true
				}
			}
			if len(ids) == 0 && !complete {
				// No row to stop at, and the caller's list is only the
				// newest slice of what there is: rows this source has that
				// the list never reached are NOT arrivals, and nothing here
				// can tell them apart from ones that are.
				//
				// A date floor was tried here and taken back out. It is only
				// valid for a truncated list in the first place, it reads
				// every unparseable date as "older than the floor" and stops
				// the walk on it, and it assumes the listing is ordered by
				// date rather than by arrival -- each of which drops real
				// arrivals while reporting "no new mail", which is the one
				// failure a mail client must not have.
				unbounded[i] = true
				return
			}
			for page := 1; page <= maxPages; page++ {
				envelopes, err := p.sourcePage(ctx, st.src, st.mailbox, page)
				if err != nil {
					// Everything gathered so far is thrown away with it.
					// Only page 1 failing leaves nothing behind; a LATER
					// page failing leaves the pages above it already
					// gathered, and handing those back would prepend rows
					// that were never bounded -- and worse, make the next
					// walk stop on one of them and never reach what is
					// below.
					st.items = nil
					// Reported through Failed, deliberately NOT through
					// unbounded: with nothing gathered for this source no
					// gap can open under it, and its boundary has not moved
					// -- the next fetch picks its arrivals up. Making the
					// caller re-merge everything over one source's transient
					// failure would throw the cheap path away for nothing.
					st.failed = true
					st.errMsg = err.Error()
					return
				}
				if len(envelopes) == 0 {
					// Ran dry without ever meeting a held row. That bounds
					// the source ONLY if the caller's list is complete:
					// everything this source has is then above a list that
					// already held all of it. Against a truncated list it
					// proves nothing -- every held id of this source may
					// simply have stopped matching (a `not flag seen` source
					// whose rows were all read, say), and what came back is
					// then the old rows from below the cut, not arrivals.
					if !complete {
						unbounded[i] = true
					}
					return
				}
				for j, e := range envelopes {
					if ids[e.ID] {
						for _, a := range envelopes[:j] {
							st.items = append(st.items, unified(a, st, st.index))
						}
						return
					}
				}
				for _, a := range envelopes {
					st.items = append(st.items, unified(a, st, st.index))
				}
			}
			unbounded[i] = true
		}(i, st)
	}
	wg.Wait()

	var failed []string
	for _, st := range states {
		if st.failed {
			failed = append(failed, st.name())
		}
	}
	var names []string
	for i, st := range states {
		// Deliberately NOT st.exhausted: resolveMailboxes sets that for a
		// source whose own mailbox did not resolve, which mergeSources
		// leaves out of the merge entirely -- so the caller holds no rows
		// from it and cannot be missing any either.
		if unbounded[i] {
			names = append(names, st.name())
		}
	}
	arrived := collectItems(states)
	sort.Sort(newByDateDesc(arrived))
	return arrived, names, failed, mergeError(states)
}

// splitOrderBy divides a shared-query-language query into its filter and its
// sort, the way himalaya's own parser does: at the LAST "order by", which is
// where that clause has to live. The sort is "" when there is none.
func splitOrderBy(query string) (filter, sort string) {
	lower := strings.ToLower(query)
	i := strings.LastIndex(lower, "order by")
	if i < 0 {
		return strings.TrimSpace(query), ""
	}
	return strings.TrimSpace(query[:i]), strings.TrimSpace(query[i+len("order by"):])
}

// boundedQuery is {query} restricted to messages after {day}.
//
// Any "order by" of the source's own is lifted out and put back at the end:
// himalaya splits a query at the last "order by" and parses what precedes it
// as the filter, so the obvious `(<query>) and after <day>` is a parse ERROR
// for any source that sorts -- which, before this, made such a source fail
// every single fetch against a truncated view.
//
// {day} is two days back from the row being bounded, not one. `after D` is
// strictly after D (IMAP translates it to SENTSINCE D+1, local evaluation
// compares date_naive() > D), and it reads the Date: header, whose calendar
// day depends on the sender's own offset: a message genuinely newer than the
// bound can still carry an earlier day. Two days covers the whole +14..-12
// range; the extra rows it lets through are dropped by the caller.
func boundedQuery(query, day string) string {
	filter, sort := splitOrderBy(query)
	out := "after " + day
	if filter != "" {
		out = "(" + filter + ") and " + out
	}
	if sort != "" {
		out += " order by " + sort
	}
	return out
}

// fetchNewQuery fills {st}.items with the query source's own result set over
// the range the caller's list covers, and says whether that range could be
// bounded at all.
//
// {complete} (the caller holds everything its sources have) needs no bound:
// the whole result set IS the range, so it is drained outright. Otherwise
// the caller holds only the newest slice, and the range stops where that
// slice does -- see boundedQuery, which also says why the bound is two days
// back and not one. The rows that slack lets through are older than the
// caller's own last row, and the caller drops them.
//
// False when the range cannot be bounded: {since} missing or unparseable
// with an incomplete list (nothing to anchor the clause to), the search
// failing, or its results running past {maxPages} (the result set is bigger
// than the walk budget, so what came back is not provably all of it).
//
// Everything found is returned, held rows included: the caller differences
// against its own list, which is the only place the FULL set of held ids
// lives (what travels here is capped per source).
//
// {ctx} is the caller's for this source (sourceCtx): every himalaya
// process of every search is bounded on its own.
func (p plugin) fetchNewQuery(ctx context.Context, st *sourceState, since string, complete bool, maxPages int) bool {
	query := st.src.Query
	if !complete {
		at := envelopeTime(since)
		if at.IsZero() {
			return false
		}
		query = boundedQuery(query, at.AddDate(0, 0, -2).Format("2006-01-02"))
	}
	var lastErr error
	found, failed, truncated := drainSearchUpTo(func(page int) ([]himalayacli.Envelope, error) {
		envelopes, err := p.client.Search(ctx, st.src.Account, st.mailbox, query, page, st.src.PageSize)
		lastErr = err
		return envelopes, err
	}, maxPages)
	if failed {
		st.failed = true
		st.errMsg = "search failed"
		if lastErr != nil {
			st.errMsg = lastErr.Error()
		}
		// Not unbounded, for the same reason a plain source's failure is
		// not: nothing was gathered for it.
		return true
	}
	if truncated {
		return false
	}
	for _, e := range found {
		st.items = append(st.items, unified(e, st, st.index))
	}
	return true
}
