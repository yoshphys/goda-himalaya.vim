package himalayacli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// answerMailboxes is what a fake himalaya prints for one mailbox.
const answerMailboxes = `echo '{"mailboxes":[{"name":"INBOX","role":"inbox"}]}'`

// A himalaya process that does not answer within the bound its context
// carries is killed, and the call fails with a *TimeoutError saying so.
func TestCallTimeoutFailsAProcessThatDoesNotAnswer(t *testing.T) {
	c := newScriptClient(t, "exec sleep 6\n")
	ctx := WithCallTimeout(context.Background(), 300*time.Millisecond)
	start := time.Now()
	_, err := c.Mailboxes(ctx, "a")
	if took := time.Since(start); took > 3*time.Second {
		t.Errorf("returned only after %s: the bound did not hold", took.Round(time.Millisecond))
	}
	var timeout *TimeoutError
	if !errors.As(err, &timeout) || timeout.Bound != 300*time.Millisecond {
		t.Fatalf("got %v, want a *TimeoutError of 300ms", err)
	}
	if err.Error() != "no answer within 300ms" {
		t.Errorf("got %q, want \"no answer within 300ms\"", err)
	}
}

// One that answers within the bound is not touched, and neither is any
// under a context with no bound: none ever set, or one of zero or less.
func TestCallTimeoutLeavesAnAnswerInTimeAlone(t *testing.T) {
	c := newScriptClient(t, "sleep 0.3\n"+answerMailboxes+"\n")
	for name, ctx := range map[string]context.Context{
		"in time":  WithCallTimeout(context.Background(), 5*time.Second),
		"none":     context.Background(),
		"zero":     WithCallTimeout(context.Background(), 0),
		"negative": WithCallTimeout(context.Background(), -time.Second),
		// The innermost bound is the one that counts, so that a caller
		// can lift one set further out.
		"lifted": WithCallTimeout(WithCallTimeout(context.Background(), time.Millisecond), 0),
	} {
		got, err := c.Mailboxes(ctx, "a")
		if err != nil || len(got) != 1 {
			t.Errorf("%s: got %v, %v; want the one mailbox and no error", name, got, err)
		}
	}
}

// The context itself ending -- cancelled, or past a deadline of its own
// -- is not the bound passing: the error is not a *TimeoutError, whose
// "no answer within ..." would name a bound that never ran out.
func TestCallTimeoutIsNotTheContextEnding(t *testing.T) {
	c := newScriptClient(t, "exec sleep 6\n")
	cancelled, cancel := context.WithCancel(context.Background())
	time.AfterFunc(200*time.Millisecond, cancel)
	expired, cancelExpired := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancelExpired()
	for name, parent := range map[string]context.Context{"cancelled": cancelled, "past its deadline": expired} {
		start := time.Now()
		_, err := c.Mailboxes(WithCallTimeout(parent, 5*time.Second), "a")
		if took := time.Since(start); took > 3*time.Second {
			t.Errorf("%s: returned only after %s", name, took.Round(time.Millisecond))
		}
		var timeout *TimeoutError
		if err == nil || errors.As(err, &timeout) {
			t.Errorf("%s: got %v, want an error that is not a *TimeoutError", name, err)
		}
	}
}

// The bound is written in whole seconds when it is that, however many,
// the way the option setting it is.
func TestTimeoutErrorText(t *testing.T) {
	for bound, want := range map[time.Duration]string{
		30 * time.Second:        "no answer within 30s",
		90 * time.Second:        "no answer within 90s",
		600 * time.Second:       "no answer within 600s",
		1500 * time.Millisecond: "no answer within 1.5s",
	} {
		if got := (&TimeoutError{Bound: bound}).Error(); got != want {
			t.Errorf("%s: got %q, want %q", bound, got, want)
		}
	}
}

// manyDateless is a fake himalaya whose listing and search both answer
// with five envelopes that have no date, and whose `message read` --
// what fills a date in -- notes the id it was asked for in {log}, a line
// each, and then behaves as {read} says.
func manyDateless(log, read string) string {
	rows := make([]string, 5)
	for i := range rows {
		rows[i] = `{"id":"` + string(rune('1'+i)) + `","subject":"s","from":[],"to":[],"date":null,"flags":[]}`
	}
	return `if [ "$1 $2" = "message read" ]; then echo "$3" >> ` + log + `; ` + read + `; fi
echo '{"envelopes":[` + strings.Join(rows, ",") + `]}'
`
}

// listAndSearch is the two calls that fill in missing dates, by name.
func listAndSearch(c *Client) map[string]func(context.Context) ([]Envelope, error) {
	return map[string]func(context.Context) ([]Envelope, error){
		"list": func(ctx context.Context) ([]Envelope, error) { return c.Envelopes(ctx, "a", "INBOX", 1, 25) },
		"search": func(ctx context.Context) ([]Envelope, error) {
			return c.Search(ctx, "a", "INBOX", "flag flagged", 1, 25)
		},
	}
}

// Each himalaya process has the bound to itself: a page whose missing
// dates take five reads, every one of them answering in time, is an
// answer even though the page as a whole took longer than the bound.
func TestCallTimeoutBoundsEachReadOfAPageOnItsOwn(t *testing.T) {
	log := filepath.Join(t.TempDir(), "reads")
	// printf, not echo: some shells' echo would turn the \r\n into the
	// characters themselves, which JSON does not allow inside a string.
	read := `sleep 0.3; printf '%s\n' '{"message":"Received: by mx; Mon, 05 Jan 2026 03:00:00 +0900\r\nSubject: s\r\n\r\nbody"}'; exit 0`
	c := newScriptClient(t, manyDateless(log, read))
	for name, call := range listAndSearch(c) {
		start := time.Now()
		got, err := call(WithCallTimeout(context.Background(), time.Second))
		if took := time.Since(start); took < time.Second {
			t.Fatalf("%s: took %s, which the bound would cover as a whole: the test shows nothing", name, took)
		}
		if err != nil || len(got) != 5 {
			t.Fatalf("%s: got %d rows, %v; want 5 and no error", name, len(got), err)
		}
		for _, e := range got {
			if e.Date == "" {
				t.Errorf("%s: row %s has no date", name, e.ID)
			}
		}
	}
}

// A read that gets no answer within the bound fails the page, with the
// *TimeoutError, at that read: the reads after it are not tried, each of
// which would wait the bound out again on a server that has stopped
// answering.
func TestCallTimeoutFailsAPageAtTheFirstReadWithoutAnAnswer(t *testing.T) {
	for _, name := range []string{"list", "search"} {
		log := filepath.Join(t.TempDir(), "reads")
		c := newScriptClient(t, manyDateless(log, "exec sleep 6"))
		got, err := listAndSearch(c)[name](WithCallTimeout(context.Background(), 300*time.Millisecond))
		var timeout *TimeoutError
		if !errors.As(err, &timeout) || got != nil {
			t.Errorf("%s: got %v, %v; want no rows and a *TimeoutError", name, got, err)
		}
		if err != nil && !strings.HasSuffix(err.Error(), "filling in dates: no answer within 300ms") {
			t.Errorf("%s: got %q, want it to end \"filling in dates: no answer within 300ms\"", name, err)
		}
		reads, _ := os.ReadFile(log)
		if string(reads) != "1\n" {
			t.Errorf("%s: read %q, want only message 1", name, reads)
		}
	}
}

// A read that fails for a reason of the message's own is still only a
// date left empty under a bound, as it is without one.
func TestCallTimeoutKeepsARowWhoseReadFails(t *testing.T) {
	log := filepath.Join(t.TempDir(), "reads")
	c := newScriptClient(t, manyDateless(log, "echo gone >&2; exit 1"))
	got, err := c.Envelopes(WithCallTimeout(context.Background(), 5*time.Second), "a", "INBOX", 1, 25)
	if err != nil || len(got) != 5 || got[0].Date != "" {
		t.Errorf("got %v, %v; want the five rows, undated, and no error", got, err)
	}
}
