package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

func TestInboxMailboxNameByRole(t *testing.T) {
	got := inboxMailboxName([]himalayacli.Mailbox{
		{Name: "Sent", Role: "sent"},
		{Name: "受信トレイ", Role: "inbox"},
	})
	if got != "受信トレイ" {
		t.Errorf("got %q", got)
	}
}

func TestInboxMailboxNameFallsBackToLiteralName(t *testing.T) {
	got := inboxMailboxName([]himalayacli.Mailbox{
		{Name: "Sent"},
		{Name: "INBOX"},
	})
	if got != "INBOX" {
		t.Errorf("got %q", got)
	}
}

func TestInboxMailboxNameNone(t *testing.T) {
	got := inboxMailboxName([]himalayacli.Mailbox{{Name: "Sent", Role: "sent"}})
	if got != "" {
		t.Errorf("got %q", got)
	}
}

func TestEnvelopeTimeOrdering(t *testing.T) {
	older := envelopeTime("2026-11-22T19:12:17+09:00")
	newer := envelopeTime("2026-11-22T19:18:48+09:00")
	if !newer.After(older) {
		t.Errorf("expected %v after %v", newer, older)
	}
}

func TestEnvelopeTimeUnparsable(t *testing.T) {
	if !envelopeTime("not a date").IsZero() {
		t.Errorf("expected zero time for an unparsable date")
	}
}

// byDateDesc's Swap must keep {dates} and {envelopes} permuted in
// lockstep (see its own doc comment in merge.go): this sorts a mix of
// distinct, equal and unparsable dates and checks both the resulting
// order AND that each envelope's own precomputed date (by its id)
// still matches what envelopeTime(envelope.Date) would give directly.
func TestByDateDescSortsNewestFirstKeepingDatesInLockstep(t *testing.T) {
	envelopes := []UnifiedEnvelope{
		{Envelope: himalayacli.Envelope{ID: "mid-a", Date: "2026-11-22T19:12:17+09:00"}},
		{Envelope: himalayacli.Envelope{ID: "newest", Date: "2026-11-22T19:18:48+09:00"}},
		{Envelope: himalayacli.Envelope{ID: "unparsable", Date: "not a date"}},
		{Envelope: himalayacli.Envelope{ID: "mid-b", Date: "2026-11-22T19:12:17+09:00"}},
		{Envelope: himalayacli.Envelope{ID: "oldest", Date: "2026-11-20T00:00:00+09:00"}},
	}
	sorted := newByDateDesc(envelopes)
	dates := sorted.dates
	sort.Stable(sorted)

	gotIDs := make([]string, len(envelopes))
	for i, e := range envelopes {
		gotIDs[i] = e.ID
	}
	// "mid-a" before "mid-b": equal dates, both empty Account/Mailbox,
	// so the tie is broken by ID ("mid-a" < "mid-b" -- see
	// TestByDateDescTieBreakIsDeterministicRegardlessOfInsertionOrder for
	// proof this is the ID tie-break itself, not incidental ordering).
	// The unparsable one sorts last (zero time, see envelopeTime's own
	// doc comment), after "oldest".
	want := []string{"newest", "mid-a", "mid-b", "oldest", "unparsable"}
	if !reflect.DeepEqual(gotIDs, want) {
		t.Fatalf("got order %v, want %v", gotIDs, want)
	}
	for i, e := range envelopes {
		if !dates[i].Equal(envelopeTime(e.Date)) {
			t.Errorf("index %d: dates[i]=%v no longer matches envelope %q's own Date=%q (got re-parsed %v) -- Swap let dates/envelopes drift out of lockstep",
				i, dates[i], e.ID, e.Date, envelopeTime(e.Date))
		}
	}
}

// Same-date ties must be broken by (Account, Mailbox, ID) alone, not
// by whatever order the envelopes happened to arrive in: mergeSources
// can rebuild its own input very differently between one reload/
// load-more and the next (see byDateDesc's own doc comment), so two
// runs over the SAME underlying envelopes, fed in deliberately
// different orders, must still come out identically sorted.
func TestByDateDescTieBreakIsDeterministicRegardlessOfInsertionOrder(t *testing.T) {
	same := "2026-11-22T19:12:17+09:00"
	a := []UnifiedEnvelope{
		{Envelope: himalayacli.Envelope{ID: "1", Date: same}, Account: "acct-b", Mailbox: "INBOX"},
		{Envelope: himalayacli.Envelope{ID: "2", Date: same}, Account: "acct-a", Mailbox: "Sent"},
		{Envelope: himalayacli.Envelope{ID: "3", Date: same}, Account: "acct-a", Mailbox: "INBOX"},
	}
	b := []UnifiedEnvelope{a[2], a[0], a[1]} // same 3 envelopes, reversed-ish order
	sort.Stable(newByDateDesc(a))
	sort.Stable(newByDateDesc(b))

	idsOf := func(es []UnifiedEnvelope) []string {
		ids := make([]string, len(es))
		for i, e := range es {
			ids[i] = e.ID
		}
		return ids
	}
	gotA, gotB := idsOf(a), idsOf(b)
	// acct-a/INBOX (id 3) < acct-a/Sent (id 2) < acct-b/INBOX (id 1).
	want := []string{"3", "2", "1"}
	if !reflect.DeepEqual(gotA, want) {
		t.Errorf("insertion order 1: got %v, want %v", gotA, want)
	}
	if !reflect.DeepEqual(gotB, want) {
		t.Errorf("insertion order 2: got %v, want %v (must match insertion order 1 exactly)", gotB, want)
	}
}

func envAt(id, date string) UnifiedEnvelope {
	return UnifiedEnvelope{Envelope: himalayacli.Envelope{ID: id, Date: date}}
}

// nthNewestDate's own n must be 1-based and exact: the counterexample
// from this feature's own design discussion -- A's top 3 = [10,9,3],
// B's top 3 = [8,7,6], true global top 6 = [10,9,8,7,6,5] (B's 4th,
// never independently sampled) -- starts from exactly this function:
// n=6 over A's+B's own samples (only 6 items total) must return A's
// own 3rd (date "3"), the naive top-6 boundary that round 2 exists to
// correct, not anything else.
func TestNthNewestDateReturnsTheExactBoundary(t *testing.T) {
	items := []UnifiedEnvelope{
		envAt("a1", "2020-01-10T00:00:00Z"), envAt("a2", "2020-01-09T00:00:00Z"), envAt("a3", "2020-01-03T00:00:00Z"),
		envAt("b1", "2020-01-08T00:00:00Z"), envAt("b2", "2020-01-07T00:00:00Z"), envAt("b3", "2020-01-06T00:00:00Z"),
	}
	got, ok := nthNewestDate(items, 6)
	if !ok {
		t.Fatal("expected ok=true: exactly 6 items for n=6")
	}
	want, _ := time.Parse(time.RFC3339, "2020-01-03T00:00:00Z")
	if !got.Equal(want) {
		t.Errorf("got %v, want %v (a3's own date, the top-6 boundary of this under-sampled set)", got, want)
	}
}

func TestNthNewestDateNotEnoughItems(t *testing.T) {
	items := []UnifiedEnvelope{envAt("a1", "2020-01-10T00:00:00Z")}
	if _, ok := nthNewestDate(items, 2); ok {
		t.Error("expected ok=false: only 1 item for n=2")
	}
}

func TestNthNewestDateZeroOrNegativeNNeverMatches(t *testing.T) {
	items := []UnifiedEnvelope{envAt("a1", "2020-01-10T00:00:00Z")}
	if _, ok := nthNewestDate(items, 0); ok {
		t.Error("n=0 should never match")
	}
	if _, ok := nthNewestDate(items, -1); ok {
		t.Error("n<0 should never match")
	}
}

// A source with nothing fetched yet (len(items)==0) can never be
// ruled safe: there is nothing to compare against {marginThreshold},
// so it must still be (re)fetched.
func TestNeedsCompleteRefetchEmptyAlwaysTrue(t *testing.T) {
	st := &sourceState{}
	margin, _ := time.Parse(time.RFC3339, "2020-01-01T00:00:00Z")
	if !needsCompleteRefetch(st, margin) {
		t.Error("an empty source must always need a complete refetch")
	}
}

// Once a source's own oldest fetched item has dipped strictly below
// {marginThreshold}, round 1 already proved there is nothing of ITS
// OWN left to hide above that line (himalaya lists newest first) --
// no round-2 verification needed.
func TestNeedsCompleteRefetchSafeOnceOldestDipsBelowMargin(t *testing.T) {
	st := &sourceState{items: []UnifiedEnvelope{
		envAt("1", "2020-01-10T00:00:00Z"),
		envAt("2", "2020-01-02T00:00:00Z"), // oldest so far, < margin below
	}}
	margin, _ := time.Parse(time.RFC3339, "2020-01-03T00:00:00Z")
	if needsCompleteRefetch(st, margin) {
		t.Error("oldest item (01-02) is before the margin (01-03): should be safe, no refetch needed")
	}
}

// The boundary case from this feature's own design discussion: the
// oldest fetched item sits exactly ON (or still after) the margin, so
// there could still be more of this source's own mail hidden between
// the margin and that oldest item -- must still be treated as unsafe.
func TestNeedsCompleteRefetchUnsafeWhenOldestStillAtOrAboveMargin(t *testing.T) {
	st := &sourceState{items: []UnifiedEnvelope{
		envAt("1", "2020-01-10T00:00:00Z"),
		envAt("2", "2020-01-03T00:00:00Z"), // oldest so far, exactly AT margin
	}}
	margin, _ := time.Parse(time.RFC3339, "2020-01-03T00:00:00Z")
	if !needsCompleteRefetch(st, margin) {
		t.Error("oldest item sits exactly at the margin: must still need a complete refetch")
	}
}

func TestGenuinelyExhaustedTrueWhenEveryStateExhaustedAndNoneFailed(t *testing.T) {
	states := []*sourceState{
		{exhausted: true},
		{exhausted: true},
	}
	if !genuinelyExhausted(states) {
		t.Error("every source exhausted, none failed: must be true")
	}
}

func TestGenuinelyExhaustedFalseWhenAnySourceNotExhausted(t *testing.T) {
	states := []*sourceState{
		{exhausted: true},
		{exhausted: false},
	}
	if genuinelyExhausted(states) {
		t.Error("one source still not exhausted: must be false")
	}
}

// The actual bug this guards against: a source whose own mailbox could
// not be resolved, or whose own fetch errored (a transient network
// problem, say), is marked {exhausted: true} too (mergeSources must
// stop trying it for the rest of THIS call either way) -- but it must
// NEVER be mistaken for "genuinely out of mail", or a one-off failure
// at open time would make the Vim side believe there is nothing left
// to find, EVER, until an explicit reload (see mergeSources' own doc
// comment on its second return value).
func TestGenuinelyExhaustedFalseWhenAnySourceFailedEvenIfAllExhausted(t *testing.T) {
	states := []*sourceState{
		{exhausted: true},
		{exhausted: true, failed: true}, // e.g. a transient network error
	}
	if genuinelyExhausted(states) {
		t.Error("a failed source must never count toward genuine exhaustion, even though exhausted is also true")
	}
}

func TestGenuinelyExhaustedTrueForEmptyStates(t *testing.T) {
	if !genuinelyExhausted(nil) {
		t.Error("no sources at all: vacuously true (nothing left unexhausted)")
	}
}

// stalledOnFailed is what stops a load-more that only a failed source
// could answer from being asked for again and again: every case that
// separates it from genuinelyExhausted.
func TestStalledOnFailed(t *testing.T) {
	cases := []struct {
		name      string
		states    []*sourceState
		truncated bool
		want      bool
	}{
		{"one failed, the healthy one exhausted",
			[]*sourceState{{exhausted: true, failed: true}, {exhausted: true}}, false, true},
		{"one failed, the healthy one with more to give",
			[]*sourceState{{exhausted: true, failed: true}, {exhausted: false}}, false, false},
		{"none failed, all exhausted",
			[]*sourceState{{exhausted: true}, {exhausted: true}}, false, false},
		{"none failed, one with more to give",
			[]*sourceState{{exhausted: true}, {exhausted: false}}, false, false},
		{"every one failed",
			[]*sourceState{{exhausted: true, failed: true}, {exhausted: true, failed: true}}, false, true},
		{"failed while verifying, so not exhausted, the other exhausted",
			[]*sourceState{{failed: true}, {exhausted: true}}, false, false},
		{"failed while verifying, next to one that failed outright",
			[]*sourceState{{failed: true}, {exhausted: true, failed: true}}, false, false},
		{"one failed and the rest exhausted, but rows were cut off",
			[]*sourceState{{exhausted: true, failed: true}, {exhausted: true}}, true, false},
		{"no sources", nil, false, false},
	}
	for _, c := range cases {
		if got := stalledOnFailed(c.states, c.truncated); got != c.want {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}

// newMergePlugin builds a plugin whose himalaya is a shell script
// answering `envelope list` and `envelope search` alike out of
// per-(account,page) JSON files written by the test,
// "<account>-<page>.json", an empty list for anything missing -- and
// failing outright (exit 1) for every account in {down}. Enough to drive
// mergeSources end to end.
func newMergePlugin(t *testing.T, pages map[string]string, down ...string) plugin {
	t.Helper()
	dir := t.TempDir()
	for name, body := range pages {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for _, account := range down {
		if err := os.WriteFile(filepath.Join(dir, account+".down"), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	script := filepath.Join(dir, "fake-himalaya.sh")
	body := `#!/bin/sh
account=none
page=1
while [ $# -gt 0 ]; do
  case "$1" in
    --account=*) account=${1#--account=}; shift ;;
    --account) account=$2; shift 2 ;;
    --page=*) page=${1#--page=}; shift ;;
    --page) page=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ -f "` + dir + `/$account.down" ]; then echo 'connection refused' >&2; exit 1; fi
f="` + dir + `/$account-$page.json"
if [ -f "$f" ]; then cat "$f"; else echo '{"envelopes":[]}'; fi
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return plugin{client: himalayacli.Client{Bin: script}, cache: newCache()}
}

// The incident stalledOnFailed exists for, end to end: a short view over
// two query sources, one of them unreachable. The reachable one's rows
// arrive, the other is named as failed, the view is not exhausted (the
// failure may pass) -- and it is stalled, since no load-more can add to it
// until then.
func TestMergeSourcesStalledWhenOnlyAFailedSourceCouldGiveMore(t *testing.T) {
	p := newMergePlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u1", "2026-01-02T03:00:00+09:00") + `]}`,
	}, "dead")
	src := []BundleSource{
		{Account: "dead", Mailbox: "INBOX", Query: "flag flagged"},
		{Account: "up", Mailbox: "INBOX", Query: "flag flagged"},
	}
	got, exhausted, failed, names, errMsg, stalled := p.mergeSources(context.Background(), src, 1, 25, false, 2)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"u1"}) {
		t.Errorf("rows: got %v, want [u1]", ids)
	}
	if exhausted {
		t.Error("exhausted: a failed source must leave it false")
	}
	if !reflect.DeepEqual(failed, []int{0}) || !reflect.DeepEqual(names, []string{"dead/INBOX"}) {
		t.Errorf("failed: got %v %v, want [0] [dead/INBOX]", failed, names)
	}
	if errMsg != "" {
		t.Errorf("error: got %q, want none (one source answered)", errMsg)
	}
	if !stalled {
		t.Error("stalled: want true, only the failed source could give more")
	}
}

// What mergeSources says of the view reaches Vim in bundleMore's answer,
// under the name the Vim side reads ("stalled").
func TestBundleMoreAnswersStalled(t *testing.T) {
	p := newMergePlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u1", "2026-01-02T03:00:00+09:00") + `]}`,
	}, "dead")
	p.bg = context.Background()
	p.cancels = newCancelGroup()
	h := notifyHost{got: make(chan []any, 1)}
	sources := []any{
		map[string]any{"account": "dead", "mailbox": "INBOX", "query": "flag flagged"},
		map[string]any{"account": "up", "mailbox": "INBOX", "query": "flag flagged"},
	}
	if _, err := p.bundleMore(context.Background(), h, []any{"Cb", "tok", sources, 1}); err != nil {
		t.Fatal(err)
	}
	select {
	case call := <-h.got:
		res := call[2].(bundleMoreResult)
		if !res.Stalled || res.Exhausted || len(res.Envelopes) != 1 {
			t.Errorf("got %+v, want one row, stalled, not exhausted", res)
		}
		raw, err := json.Marshal(res)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(raw), `"stalled":true`) {
			t.Errorf("encoded as %s, want \"stalled\":true in it", raw)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("no notification")
	}
}

// With every source answering, nothing is stalled, whether the view holds
// all there is (exhausted) or was cut at its target (more to load).
func TestMergeSourcesNotStalledWithoutAFailure(t *testing.T) {
	p := newMergePlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u2", "2026-01-02T03:00:00+09:00") + `,` +
			walkEnv("u1", "2026-01-02T02:00:00+09:00") + `]}`,
	})
	src := []BundleSource{{Account: "up", Mailbox: "INBOX", Query: "flag flagged"}}
	_, exhausted, _, _, _, stalled := p.mergeSources(context.Background(), src, 1, 25, false, 1)
	if !exhausted || stalled {
		t.Errorf("all of it held: got exhausted %v stalled %v, want true false", exhausted, stalled)
	}
	got, exhausted, _, _, _, stalled := p.mergeSources(context.Background(), src, 1, 1, false, 1)
	if len(got) != 1 || exhausted || stalled {
		t.Errorf("cut at one row: got %d rows, exhausted %v stalled %v, want 1 false false",
			len(got), exhausted, stalled)
	}
}

// A failed source next to one that still has older mail does not stall
// the view: the next load-more has something to fetch.
func TestMergeSourcesNotStalledWhileAHealthySourceHasMore(t *testing.T) {
	p := newMergePlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u2", "2026-01-02T03:00:00+09:00") + `,` +
			walkEnv("u1", "2026-01-02T02:00:00+09:00") + `]}`,
	}, "dead")
	src := []BundleSource{
		{Account: "dead", Mailbox: "INBOX", Query: "flag flagged"},
		{Account: "up", Mailbox: "INBOX", Query: "flag flagged"},
	}
	// A target of exactly what its first page holds: nothing is cut off,
	// and it has not been asked for the page that would show it has no more.
	got, exhausted, failed, _, _, stalled := p.mergeSources(context.Background(), src, 1, 2, false, 2)
	if len(got) != 2 || exhausted || len(failed) != 1 || stalled {
		t.Errorf("got %d rows, exhausted %v, failed %v, stalled %v; want 2 false [0] false",
			len(got), exhausted, failed, stalled)
	}
}

// The actual bug this guards against: bundleMoreResult's own
// {error} must be non-empty when every source failed outright with
// nothing to show, or the Vim side renders this as a silent,
// unexplained empty list instead of telling the user anything failed.
func TestMergeErrorNonEmptyWhenEveryStateFailedWithNoItems(t *testing.T) {
	states := []*sourceState{
		{src: BundleSource{Account: "a", Mailbox: "Inbox"}, failed: true, errMsg: "network unreachable"},
		{src: BundleSource{Account: "b", Mailbox: "Inbox"}, failed: true, errMsg: "timed out"},
	}
	got := mergeError(states)
	if got == "" {
		t.Fatal("every source failed with no items: must be non-empty")
	}
	if !strings.Contains(got, "a/Inbox") || !strings.Contains(got, "network unreachable") ||
		!strings.Contains(got, "b/Inbox") || !strings.Contains(got, "timed out") {
		t.Errorf("expected every failed source's own account/mailbox and errMsg, got %q", got)
	}
}

func TestMergeErrorEmptyWhenOneSourceHealthy(t *testing.T) {
	states := []*sourceState{
		{src: BundleSource{Account: "a", Mailbox: "Inbox"}, failed: true, errMsg: "network unreachable"},
		{exhausted: true}, // healthy, just genuinely empty
	}
	if got := mergeError(states); got != "" {
		t.Errorf("one healthy source among several: must be empty (partial-but-real result), got %q", got)
	}
}

// A source that failed partway through (e.g. fetchRound1Wave: page 1
// succeeded, page 2 then errored) still has real mail from before
// that -- see mergeError's own doc comment for why this must not
// count as a total failure even though every state here is {failed}.
func TestMergeErrorEmptyWhenFailedSourceStillHasItems(t *testing.T) {
	states := []*sourceState{
		{failed: true, errMsg: "timed out", items: []UnifiedEnvelope{{}}},
	}
	if got := mergeError(states); got != "" {
		t.Errorf("failed source still has items from before the failure: must be empty, got %q", got)
	}
}

// Every source that errored is named by its index, whether or not it
// still has rows from before the error: either way its rows are missing
// or cut short, and the Vim side must not take them coming back later for
// new mail. An empty List, never null, when none failed.
func TestFailedSourcesNamesEveryFailedIndex(t *testing.T) {
	states := []*sourceState{
		{index: 0, src: BundleSource{Account: "a"}, mailbox: "INBOX"},
		{index: 1, src: BundleSource{Account: "b"}, mailbox: "INBOX", failed: true, errMsg: "timed out"},
		{index: 2, src: BundleSource{Account: "c", Mailbox: "Inbox"}, mailbox: "Inbox", failed: true, items: []UnifiedEnvelope{{}}},
		{index: 3, exhausted: true},
	}
	failed, names := failedSources(states)
	if !reflect.DeepEqual(failed, []int{1, 2}) || !reflect.DeepEqual(names, []string{"b/INBOX", "c/Inbox"}) {
		t.Errorf("failedSources = %v %v, want [1 2] [b/INBOX c/Inbox]", failed, names)
	}
	unresolved := []*sourceState{{index: 0, src: BundleSource{Account: "d"}, failed: true}}
	if _, names := failedSources(unresolved); !reflect.DeepEqual(names, []string{"d/(inbox)"}) {
		t.Errorf("an inbox that did not resolve is named %v, want [d/(inbox)]", names)
	}
	failed, names = failedSources(states[:1])
	if failed == nil || len(failed) != 0 || names == nil || len(names) != 0 {
		t.Errorf("none failed: failedSources = %#v %#v, want empty, non-nil slices", failed, names)
	}
}

// A timed-out bundleMore answers with an error and Lists, never nulls,
// where Vim reads the failed sources.
func TestTimedOutMoreResultIsAnErrorWithEmptyLists(t *testing.T) {
	b, err := json.Marshal(timedOutMoreResult(5))
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if got["error"] == "" || got["exhausted"] != false {
		t.Errorf("timed out: %s", b)
	}
	for _, key := range []string{"failed", "failedNames"} {
		if l, ok := got[key].([]any); !ok || len(l) != 0 {
			t.Errorf("timed out: %s is %v, want an empty List", key, got[key])
		}
	}
}

func TestMergeErrorEmptyForEmptyStates(t *testing.T) {
	if got := mergeError(nil); got != "" {
		t.Errorf("no sources at all: must be empty, got %q", got)
	}
}

func TestDrainSearchEmptyFirstPage(t *testing.T) {
	calls := 0
	verified, failed := drainSearch(func(page int) ([]himalayacli.Envelope, error) {
		calls++
		return nil, nil
	})
	if failed {
		t.Error("an empty first page is genuinely done, not a failure")
	}
	if len(verified) != 0 {
		t.Errorf("got %d envelopes, want 0", len(verified))
	}
	if calls != 1 {
		t.Errorf("must stop after the first empty page, got %d calls", calls)
	}
}

func TestDrainSearchCollectsAcrossMultiplePages(t *testing.T) {
	pages := [][]himalayacli.Envelope{
		{{ID: "1"}, {ID: "2"}},
		{{ID: "3"}},
		{}, // page 3: empty, genuinely done
	}
	verified, failed := drainSearch(func(page int) ([]himalayacli.Envelope, error) {
		return pages[page-1], nil
	})
	if failed {
		t.Fatal("must not report failed")
	}
	got := make([]string, len(verified))
	for i, e := range verified {
		got[i] = e.ID
	}
	want := []string{"1", "2", "3"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// The specific bug this whole helper exists to prevent: a page erroring
// AFTER earlier pages already succeeded must discard everything, not
// return the partial result gathered so far -- a caller that used that
// partial slice as if it were complete would silently show less mail
// than an earlier round already safely knew existed (see verifySources'
// own doc comment).
func TestDrainSearchDiscardsPartialResultOnLaterPageError(t *testing.T) {
	boom := errors.New("boom")
	verified, failed := drainSearch(func(page int) ([]himalayacli.Envelope, error) {
		if page == 1 {
			return []himalayacli.Envelope{{ID: "1"}, {ID: "2"}}, nil
		}
		return nil, boom
	})
	if !failed {
		t.Fatal("a page 2 error must report failed=true")
	}
	if verified != nil {
		t.Errorf("must discard the partial page-1 result entirely, got %v", verified)
	}
}

// The page-1-itself-errors case: must still report failed, not "0
// envelopes, genuinely done" (those must stay distinguishable to the
// caller -- an error is not the same as "this source has no mail").
func TestDrainSearchFailsOnFirstPageError(t *testing.T) {
	_, failed := drainSearch(func(page int) ([]himalayacli.Envelope, error) {
		return nil, errors.New("boom")
	})
	if !failed {
		t.Error("a page-1 error must report failed=true, not be mistaken for an empty result")
	}
}
