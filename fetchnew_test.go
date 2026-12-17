package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// newWalkPlugin builds a plugin whose himalaya is a shell script answering
// `envelope list` out of per-(mailbox,page) JSON files written by the test:
// "<mailbox>-<page>.json", an empty list for anything missing. Enough to
// drive fetchNewSince, which only ever calls that one subcommand.
func newWalkPlugin(t *testing.T, pages map[string]string) plugin {
	t.Helper()
	dir := t.TempDir()
	for name, body := range pages {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	script := filepath.Join(dir, "fake-himalaya.sh")
	// accountMailboxArgs passes --mailbox=NAME as ONE argv entry, while
	// --page is two; match both shapes rather than guess, or a test with
	// more than one mailbox reads the wrong file in silence.
	body := `#!/bin/sh
mbox=INBOX
page=1
while [ $# -gt 0 ]; do
  case "$1" in
    --mailbox=*) mbox=${1#--mailbox=}; shift ;;
    --mailbox) mbox=$2; shift 2 ;;
    --page=*) page=${1#--page=}; shift ;;
    --page) page=$2; shift 2 ;;
    *) shift ;;
  esac
done
f="` + dir + `/$mbox-$page.json"
if [ -f "$f" ]; then cat "$f"; else echo '{"envelopes":[]}'; fi
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return plugin{client: himalayacli.Client{Bin: script}, cache: newCache()}
}

func walkEnv(id, date string) string {
	return `{"id":"` + id + `","subject":"s","from":[{"name":"","email":"a@e"}],` +
		`"to":[],"date":"` + date + `","flags":[]}`
}

// A held row turning up is the boundary: only what sat above it is new.
func TestFetchNewSinceBoundary(t *testing.T) {
	p := newWalkPlugin(t, map[string]string{
		"INBOX-1": `{"envelopes":[` + walkEnv("n2", "2026-01-02T03:00:00+09:00") + `,` +
			walkEnv("n1", "2026-01-02T02:00:00+09:00") + `,` +
			walkEnv("h1", "2026-01-02T01:00:00+09:00") + `]}`,
	})
	held := [][]string{{"h1"}}
	got, unbounded, failed, errMsg := p.fetchNewSince(context.Background(),
		[]MailboxSource{{Account: "a", Mailbox: "INBOX"}}, held, false, "", 5, 1)
	if errMsg != "" || len(unbounded) != 0 || len(failed) != 0 {
		t.Fatalf("err=%q unbounded=%v failed=%v", errMsg, unbounded, failed)
	}
	if len(got) != 2 || got[0].ID != "n2" || got[1].ID != "n1" {
		t.Fatalf("arrived = %v, want n2 n1", walkIDs(got))
	}
}

// Running dry without meeting a held row proves nothing against a list that
// is only the newest slice: every held id may simply have stopped matching,
// and what came back is then the rows from below the cut, not arrivals.
func TestFetchNewSinceRanDryTruncated(t *testing.T) {
	p := newWalkPlugin(t, map[string]string{
		"INBOX-1": `{"envelopes":[` + walkEnv("old9", "2026-01-01T09:00:00+09:00") + `]}`,
	})
	held := [][]string{{"gone"}}
	src := []MailboxSource{{Account: "a", Mailbox: "INBOX"}}

	got, unbounded, _, _ := p.fetchNewSince(context.Background(), src, held, false, "", 5, 1)
	if len(unbounded) != 1 {
		t.Fatalf("truncated: unbounded = %v, want the source named", unbounded)
	}
	_ = got

	// Complete, and the same walk IS bounded: whatever the source has now is
	// above a list that already held all of it.
	got, unbounded, _, _ = p.fetchNewSince(context.Background(), src, held, true, "", 5, 1)
	if len(unbounded) != 0 {
		t.Fatalf("complete: unbounded = %v, want none", unbounded)
	}
	if len(got) != 1 || got[0].ID != "old9" {
		t.Fatalf("complete: arrived = %v, want old9", walkIDs(got))
	}
}

// Nothing held at all is the same question, answered the same way.
func TestFetchNewSinceNothingHeld(t *testing.T) {
	p := newWalkPlugin(t, map[string]string{
		"INBOX-1": `{"envelopes":[` + walkEnv("x1", "2026-01-02T03:00:00+09:00") + `]}`,
	})
	src := []MailboxSource{{Account: "a", Mailbox: "INBOX"}}
	if _, unbounded, _, _ := p.fetchNewSince(context.Background(), src,
		[][]string{nil}, false, "", 5, 1); len(unbounded) != 1 {
		t.Fatalf("truncated: unbounded = %v, want the source named", unbounded)
	}
	got, unbounded, _, _ := p.fetchNewSince(context.Background(), src,
		[][]string{nil}, true, "", 5, 1)
	if len(unbounded) != 0 || len(got) != 1 {
		t.Fatalf("complete: arrived = %v unbounded = %v", walkIDs(got), unbounded)
	}
}

// Walking past the budget cannot be bounded either way.
func TestFetchNewSinceCapExceeded(t *testing.T) {
	pages := map[string]string{}
	for i := 1; i <= 4; i++ {
		pages["INBOX-"+string(rune('0'+i))] = `{"envelopes":[` +
			walkEnv("p"+string(rune('0'+i)), "2026-01-02T03:00:00+09:00") + `]}`
	}
	p := newWalkPlugin(t, pages)
	held := [][]string{{"deep"}}
	_, unbounded, _, _ := p.fetchNewSince(context.Background(),
		[]MailboxSource{{Account: "a", Mailbox: "INBOX"}}, held, true, "", 2, 1)
	if len(unbounded) != 1 {
		t.Fatalf("unbounded = %v, want the source named", unbounded)
	}
}

func walkIDs(envelopes []UnifiedEnvelope) []string {
	out := []string{}
	for _, e := range envelopes {
		out = append(out, e.ID)
	}
	return out
}

// A query source is re-evaluated rather than walked: a message that newly
// matches it comes back even though its own Date: puts it BELOW the newest
// row the caller holds, which no amount of paging from the top would reach.
func TestFetchNewSinceQueryReevaluated(t *testing.T) {
	// The fake answers `envelope search` out of the same per-page files;
	// which rows those are is the test's choice, standing in for "what the
	// query matches now".
	p := newWalkPlugin(t, map[string]string{
		"INBOX-1": `{"envelopes":[` +
			walkEnv("newer", "2026-01-02T05:00:00+09:00") + `,` +
			walkEnv("h1", "2026-01-02T04:00:00+09:00") + `,` +
			walkEnv("rejoined", "2026-01-01T09:00:00+09:00") + `]}`,
	})
	src := []MailboxSource{{Account: "a", Mailbox: "INBOX", Query: "not flag seen"}}
	held := [][]string{{"h1"}}
	got, unbounded, failed, errMsg := p.fetchNewSince(context.Background(),
		src, held, true, "", 5, 1)
	if errMsg != "" || len(unbounded) != 0 || len(failed) != 0 {
		t.Fatalf("err=%q unbounded=%v failed=%v", errMsg, unbounded, failed)
	}
	// Everything the query matches comes back, held rows included: the
	// caller differences against its own full list.
	if len(got) != 3 {
		t.Fatalf("arrived = %v, want all three", walkIDs(got))
	}
	var sawRejoined bool
	for _, e := range got {
		if e.ID == "rejoined" {
			sawRejoined = true
		}
		if e.Source != 0 {
			t.Fatalf("%s carries source %d, want 0", e.ID, e.Source)
		}
		if e.At == 0 {
			t.Fatalf("%s carries no sort key", e.ID)
		}
	}
	if !sawRejoined {
		t.Fatal("the row below the boundary was not returned")
	}
}

// Without a date to anchor it, an incomplete list cannot bound a query.
func TestFetchNewSinceQueryNeedsSince(t *testing.T) {
	p := newWalkPlugin(t, map[string]string{
		"INBOX-1": `{"envelopes":[` + walkEnv("x", "2026-01-02T05:00:00+09:00") + `]}`,
	})
	src := []MailboxSource{{Account: "a", Mailbox: "INBOX", Query: "flag flagged"}}
	_, unbounded, _, _ := p.fetchNewSince(context.Background(),
		src, [][]string{{"h"}}, false, "", 5, 1)
	if len(unbounded) != 1 {
		t.Fatalf("unbounded = %v, want the source named", unbounded)
	}
}

// boundedQuery has to put a source's own "order by" back at the END: himalaya
// splits a query at the last one and parses what precedes it as the filter,
// so wrapping the whole thing in parentheses is a parse error.
func TestBoundedQuery(t *testing.T) {
	for _, c := range []struct{ query, want string }{
		{"", "after 2026-12-10"},
		{"flag flagged", "(flag flagged) and after 2026-12-10"},
		{"flag seen order by date asc",
			"(flag seen) and after 2026-12-10 order by date asc"},
		{"ORDER BY from", "after 2026-12-10 order by from"},
		// Only the LAST one divides it, as himalaya's own rsplit does.
		{"subject order by order by date",
			"(subject order by) and after 2026-12-10 order by date"},
	} {
		if got := boundedQuery(c.query, "2026-12-10"); got != c.want {
			t.Errorf("boundedQuery(%q) = %q, want %q", c.query, got, c.want)
		}
	}
}
