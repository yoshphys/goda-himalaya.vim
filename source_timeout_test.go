package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// hangFor is how long the fake himalaya of newHangPlugin sleeps when it
// plays a server that never answers: far longer than the bound a test
// sets (hangBound) and than the time it allows itself (hangPatience), yet
// short enough that a bound that does not hold fails the test rather than
// the whole run.
const (
	hangFor      = "8"
	hangBound    = 300 * time.Millisecond
	hangPatience = 4 * time.Second
)

// newHangPlugin builds a plugin whose himalaya is a shell script that
// answers `envelope list`, `envelope search` and `mailbox list` for an
// account out of files written by the test -- "<account>-<page>.json" a
// page of envelopes (an empty list for one missing), every account
// having the one mailbox INBOX -- except that it never answers (it
// sleeps hangFor seconds) for:
//
//   - any call for an account in {hang}["all"];
//   - an `envelope search` for an account in {hang}["search"];
//   - page 2 or later for an account in {hang}["later"];
//   - a `message read` (what fills in a date the listing lacks) for an
//     account in {hang}["read"].
//
// The plugin gives each call for one source hangBound.
func newHangPlugin(t *testing.T, pages map[string]string, hang map[string][]string) plugin {
	t.Helper()
	dir := t.TempDir()
	for name, body := range pages {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for kind, accounts := range hang {
		for _, account := range accounts {
			if err := os.WriteFile(filepath.Join(dir, account+".hang-"+kind), nil, 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	script := filepath.Join(dir, "fake-himalaya.sh")
	// exec, so that killing the script kills the sleep: a child left
	// holding the script's stdout would keep the caller reading it.
	body := `#!/bin/sh
what="$1 $2"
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
d="` + dir + `"
if [ -f "$d/$account.hang-all" ]; then exec sleep ` + hangFor + `; fi
if [ "$what" = "envelope search" ] && [ -f "$d/$account.hang-search" ]; then exec sleep ` + hangFor + `; fi
if [ "$page" -gt 1 ] && [ -f "$d/$account.hang-later" ]; then exec sleep ` + hangFor + `; fi
if [ "$what" = "message read" ] && [ -f "$d/$account.hang-read" ]; then exec sleep ` + hangFor + `; fi
if [ "$what" = "mailbox list" ]; then echo '{"mailboxes":[{"name":"INBOX","role":"inbox"}]}'; exit 0; fi
f="$d/$account-$page.json"
if [ -f "$f" ]; then cat "$f"; else echo '{"envelopes":[]}'; fi
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return plugin{client: himalayacli.Client{Bin: script}, cache: newCache(), sourceTimeout: hangBound}
}

// within fails the test when {start} is more than hangPatience ago: the
// fetch waited on the source that never answers instead of giving up on
// it.
func within(t *testing.T, start time.Time) {
	t.Helper()
	if took := time.Since(start); took > hangPatience {
		t.Errorf("took %s: waited on the source that never answers", took.Round(time.Millisecond))
	}
}

// The bound is thirty seconds unless a test says otherwise.
func TestSourceBoundDefault(t *testing.T) {
	if sourceCallTimeout != 30*time.Second {
		t.Errorf("sourceCallTimeout is %s, want 30s", sourceCallTimeout)
	}
	if got := (plugin{}).sourceBound(); got != sourceCallTimeout {
		t.Errorf("got %s, want sourceCallTimeout", got)
	}
	if got := (plugin{sourceTimeout: time.Second}).sourceBound(); got != time.Second {
		t.Errorf("overridden: got %s, want 1s", got)
	}
}

// A call that answers in time is not touched; one that does not is
// reported as such; and one cut short because the whole fetch ended keeps
// the error it had.
func TestSourceCall(t *testing.T) {
	p := plugin{sourceTimeout: 50 * time.Millisecond}
	got, err := sourceCall(context.Background(), p, func(context.Context) (int, error) { return 7, nil })
	if got != 7 || err != nil {
		t.Errorf("in time: got %d, %v", got, err)
	}
	// Waits to be cut short, as a himalaya process that never answers
	// does -- but not for ever, so that a bound that does not hold fails
	// this test instead of hanging it.
	wait := func(ctx context.Context) (int, error) {
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(3 * time.Second):
			return 0, errors.New("never cut short")
		}
	}
	start := time.Now()
	_, err = sourceCall(context.Background(), p, wait)
	if err == nil || err.Error() != "no answer within 50ms" {
		t.Errorf("too slow: got %v, want \"no answer within 50ms\"", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Errorf("too slow: gave up only after %s", time.Since(start))
	}
	parent, cancel := context.WithCancel(context.Background())
	cancel()
	_, err = sourceCall(parent, p, wait)
	if err != context.Canceled {
		t.Errorf("superseded: got %v, want the cancellation itself", err)
	}
	// The whole fetch running out of time before the call does: that is
	// the fetch's to report (bundleMore's own {timeout}), not this
	// source's.
	parent, cancel = context.WithTimeout(context.Background(), 10*time.Millisecond)
	defer cancel()
	_, err = sourceCall(parent, p, wait)
	if err != context.DeadlineExceeded {
		t.Errorf("the fetch out of time: got %v, want its own deadline error", err)
	}
}

// One source of a merge never answering: the other's rows arrive all the
// same, the silent one is named as failed, and nothing waits it out.
func TestMergeSourcesGivesUpOnASourceThatNeverAnswers(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u2", "2026-01-02T03:00:00+09:00") + `,` +
			walkEnv("u1", "2026-01-02T02:00:00+09:00") + `]}`,
	}, map[string][]string{"all": {"silent"}})
	src := []BundleSource{
		{Account: "silent", Mailbox: "INBOX"},
		{Account: "up", Mailbox: "INBOX"},
	}
	start := time.Now()
	got, exhausted, failed, names, errMsg, stalled := p.mergeSources(context.Background(), src, 1, 25, false, 2)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"u2", "u1"}) {
		t.Errorf("rows: got %v, want [u2 u1]", ids)
	}
	if !reflect.DeepEqual(failed, []int{0}) || !reflect.DeepEqual(names, []string{"silent/INBOX"}) {
		t.Errorf("failed: got %v %v, want [0] [silent/INBOX]", failed, names)
	}
	if exhausted || !stalled || errMsg != "" {
		t.Errorf("got exhausted %v, stalled %v, error %q; want false, true, none", exhausted, stalled, errMsg)
	}
}

// Every source silent: the error says no answer came, not how the
// himalaya process was ended.
func TestMergeSourcesSaysNoAnswerCame(t *testing.T) {
	p := newHangPlugin(t, nil, map[string][]string{"all": {"silent"}})
	src := []BundleSource{{Account: "silent", Mailbox: "INBOX", Query: "flag flagged"}}
	start := time.Now()
	_, _, failed, _, errMsg, _ := p.mergeSources(context.Background(), src, 1, 25, false, 1)
	within(t, start)
	if len(failed) != 1 || !strings.Contains(errMsg, "silent/INBOX: no answer within 300ms") {
		t.Errorf("got failed %v, error %q", failed, errMsg)
	}
}

// A source left to its account's inbox, whose mailboxes never get
// listed, fails alone too.
func TestResolveMailboxesGivesUpOnAnAccountThatNeverAnswers(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("u1", "2026-01-02T02:00:00+09:00") + `]}`,
	}, map[string][]string{"all": {"silent"}})
	src := []BundleSource{{Account: "silent"}, {Account: "up"}}
	start := time.Now()
	got, _, failed, names, _, _ := p.mergeSources(context.Background(), src, 1, 25, false, 2)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"u1"}) {
		t.Errorf("rows: got %v, want [u1]", ids)
	}
	if !reflect.DeepEqual(failed, []int{0}) || !reflect.DeepEqual(names, []string{"silent/(inbox)"}) {
		t.Errorf("failed: got %v %v, want [0] [silent/(inbox)]", failed, names)
	}
}

// A source whose listing answers but whose verifying search never does
// keeps the rows the listing gave and is named as failed.
func TestVerifySourcesGivesUpOnASearchThatNeverAnswers(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"half-1": `{"envelopes":[` + walkEnv("h2", "2026-01-05T03:00:00+09:00") + `,` +
			walkEnv("h1", "2026-01-05T02:00:00+09:00") + `]}`,
		"up-1": `{"envelopes":[` + walkEnv("u2", "2026-01-05T01:00:00+09:00") + `,` +
			walkEnv("u1", "2026-01-05T00:30:00+09:00") + `]}`,
	}, map[string][]string{"search": {"half"}})
	src := []BundleSource{
		{Account: "half", Mailbox: "INBOX"},
		{Account: "up", Mailbox: "INBOX"},
	}
	start := time.Now()
	// A target of two rows, which the first wave's four already pass: both
	// sources are then verified by a search.
	got, _, failed, names, _, _ := p.mergeSources(context.Background(), src, 1, 2, false, 2)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"h2", "h1"}) {
		t.Errorf("rows: got %v, want [h2 h1]", ids)
	}
	if !reflect.DeepEqual(failed, []int{0}) || !reflect.DeepEqual(names, []string{"half/INBOX"}) {
		t.Errorf("failed: got %v %v, want [0] [half/INBOX]", failed, names)
	}
}

// A fetch of new mail with one plain source and one query source never
// answering: the arrivals of the one that does answer come back, and the
// silent ones are named as failed, not as unbounded.
func TestFetchNewSinceGivesUpOnSourcesThatNeverAnswer(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"up-1": `{"envelopes":[` + walkEnv("n1", "2026-01-02T03:00:00+09:00") + `,` +
			walkEnv("h1", "2026-01-02T01:00:00+09:00") + `]}`,
	}, map[string][]string{"all": {"silent", "mute"}})
	src := []BundleSource{
		{Account: "silent", Mailbox: "INBOX"},
		{Account: "up", Mailbox: "INBOX"},
		{Account: "mute", Mailbox: "INBOX", Query: "flag flagged"},
	}
	held := [][]string{{"s1"}, {"h1"}, {}}
	start := time.Now()
	got, unbounded, failed, errMsg := p.fetchNewSince(context.Background(), src, held, true, "", 5, 3)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"n1"}) {
		t.Errorf("arrivals: got %v, want [n1]", ids)
	}
	if len(unbounded) != 0 || !reflect.DeepEqual(failed, []string{"silent/INBOX", "mute/INBOX"}) {
		t.Errorf("got unbounded %v, failed %v; want none, [silent/INBOX mute/INBOX]", unbounded, failed)
	}
	if errMsg != "" {
		t.Errorf("error: got %q, want none (one source answered)", errMsg)
	}
}

// The bound is on each call, not on the source: one whose first page
// answers and whose second never does is given up on at the second.
func TestMergeSourcesGivesUpOnALaterPage(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"late-1": `{"envelopes":[` + walkEnv("l1", "2026-01-02T03:00:00+09:00") + `]}`,
	}, map[string][]string{"later": {"late"}})
	src := []BundleSource{{Account: "late", Mailbox: "INBOX", Query: "flag flagged"}}
	start := time.Now()
	got, exhausted, failed, _, errMsg, stalled := p.mergeSources(context.Background(), src, 1, 25, false, 1)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"l1"}) {
		t.Errorf("rows: got %v, want [l1]", ids)
	}
	if len(failed) != 1 || exhausted || !stalled || errMsg != "" {
		t.Errorf("got failed %v, exhausted %v, stalled %v, error %q", failed, exhausted, stalled, errMsg)
	}
}

// A page that answers but whose missing dates cannot be filled in within
// the bound is no answer: the source is failed like any other that did
// not answer in time, rather than its rows shown undated (sorting last),
// and the page is not kept for the next fetch to find in the cache.
func TestMergeSourcesFailsASourceWhoseDatesCouldNotBeFilledIn(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"slow-1": `{"envelopes":[{"id":"d1","subject":"s","from":[],"to":[],"date":null,"flags":[]}]}`,
		"up-1":   `{"envelopes":[` + walkEnv("u1", "2026-01-02T02:00:00+09:00") + `]}`,
	}, map[string][]string{"read": {"slow"}})
	src := []BundleSource{
		{Account: "slow", Mailbox: "INBOX"},
		{Account: "up", Mailbox: "INBOX"},
	}
	start := time.Now()
	got, _, failed, names, _, _ := p.mergeSources(context.Background(), src, 1, 25, false, 2)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"u1"}) {
		t.Errorf("rows: got %v, want [u1]", ids)
	}
	if !reflect.DeepEqual(failed, []int{0}) || !reflect.DeepEqual(names, []string{"slow/INBOX"}) {
		t.Errorf("failed: got %v %v, want [0] [slow/INBOX]", failed, names)
	}
	if page, ok := p.cache.get("slow", "INBOX", 1, 0); ok {
		t.Errorf("the page was cached with its dates missing: %v", page)
	}
}

// A source whose listing answers but whose verifying search does not is
// failed, yet the view is not stalled: asking for more has the listing
// give its next page. Here that page is the one showing it has no more,
// and the view then holds all there is.
func TestMergeSourcesNotStalledByAFailedVerification(t *testing.T) {
	p := newHangPlugin(t, map[string]string{
		"half-1": `{"envelopes":[` + walkEnv("h2", "2026-01-05T03:00:00+09:00") + `,` +
			walkEnv("h1", "2026-01-05T02:00:00+09:00") + `]}`,
	}, map[string][]string{"search": {"half"}})
	src := []BundleSource{{Account: "half", Mailbox: "INBOX"}}
	start := time.Now()
	// A target of exactly the first page: reached, so the source is
	// verified, and nothing is cut off.
	got, exhausted, failed, _, errMsg, stalled := p.mergeSources(context.Background(), src, 1, 2, false, 1)
	within(t, start)
	if ids := walkIDs(got); !reflect.DeepEqual(ids, []string{"h2", "h1"}) {
		t.Errorf("rows: got %v, want [h2 h1]", ids)
	}
	if !reflect.DeepEqual(failed, []int{0}) || exhausted || errMsg != "" {
		t.Errorf("got failed %v, exhausted %v, error %q; want [0], false, none", failed, exhausted, errMsg)
	}
	if stalled {
		t.Error("stalled: want false, the listing has not been asked for its next page")
	}
	// The load-more that follows: the next page is empty, nothing is left
	// to verify, and no source failed.
	got, exhausted, failed, _, _, stalled = p.mergeSources(context.Background(), src, 2, 2, false, 1)
	if len(got) != 2 || !exhausted || len(failed) != 0 || stalled {
		t.Errorf("one page on: got %d rows, exhausted %v, failed %v, stalled %v; want 2, true, none, false",
			len(got), exhausted, failed, stalled)
	}
}
