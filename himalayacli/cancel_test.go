package himalayacli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// newScriptClient returns a Client whose himalaya is the shell script
// {body}, written into a directory of its own.
func newScriptClient(t *testing.T, body string) *Client {
	t.Helper()
	script := filepath.Join(t.TempDir(), "fake-himalaya.sh")
	if err := os.WriteFile(script, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
		t.Fatal(err)
	}
	return &Client{Bin: script}
}

// A himalaya killed because its context ended may leave a process of its
// own behind (a command it ran for a password, say) that still holds the
// output it was given. The call returns all the same, soon after the
// context ends, instead of waiting for that process to finish.
func TestRunReturnsThoughAChildStillHoldsItsOutput(t *testing.T) {
	started := filepath.Join(t.TempDir(), "started")
	// Not `exec sleep`: the script is killed, and the sleep it started in
	// the background lives on with the script's stdout and stderr.
	c := newScriptClient(t, "sleep 6 &\ntouch "+started+"\nsleep 6\n")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	// Cancelled only once the background sleep is running: a script
	// killed before it got that far would leave nothing behind.
	go func() {
		for i := 0; i < 500; i++ {
			if _, err := os.Stat(started); err == nil {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		cancel()
	}()
	start := time.Now()
	_, err := c.Mailboxes(ctx, "a")
	if took := time.Since(start); took > 4*time.Second {
		t.Errorf("returned only after %s: waited for the process left behind", took.Round(time.Millisecond))
	}
	if err == nil {
		t.Error("got no error from a himalaya that was killed")
	}
}

// A himalaya that has answered and exited is not failed by a process it
// left behind holding its output: what it wrote is the answer.
func TestRunTakesTheAnswerOfAHimalayaThatLeftAChildBehind(t *testing.T) {
	c := newScriptClient(t, "sleep 4 &\necho '{\"mailboxes\":[{\"name\":\"INBOX\",\"role\":\"inbox\"}]}'\n")
	start := time.Now()
	got, err := c.Mailboxes(context.Background(), "a")
	if took := time.Since(start); took > 3*time.Second {
		t.Errorf("returned only after %s: waited for the process left behind", took.Round(time.Millisecond))
	}
	if err != nil || len(got) != 1 || got[0].Name != "INBOX" {
		t.Errorf("got %v, %v; want the one mailbox and no error", got, err)
	}
}

// dateless is a fake himalaya whose listing and search both answer with
// one envelope that has no date, and whose `message read` -- what fills
// the date in -- behaves as {read} says.
func dateless(read string) string {
	return `if [ "$1 $2" = "message read" ]; then ` + read + `; fi
echo '{"envelopes":[{"id":"7","subject":"s","from":[],"to":[],"date":null,"flags":[]}]}'
`
}

// A page whose dates could not all be filled in because the context ended
// first is an error, for a listing and for a search alike: handed back as
// an answer it would be taken for the page, missing dates and all, and
// kept (the caller caches a listing), its rows sorting last from then on.
func TestEnvelopesFailWhenFillingInDatesIsCutShort(t *testing.T) {
	c := newScriptClient(t, dateless("exec sleep 6"))
	for name, call := range map[string]func(context.Context) ([]Envelope, error){
		"list": func(ctx context.Context) ([]Envelope, error) { return c.Envelopes(ctx, "a", "INBOX", 1, 25) },
		"search": func(ctx context.Context) ([]Envelope, error) {
			return c.Search(ctx, "a", "INBOX", "flag flagged", 1, 25)
		},
	} {
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		got, err := call(ctx)
		cancel()
		if !errors.Is(err, context.DeadlineExceeded) || got != nil {
			t.Errorf("%s: got %v, %v; want no rows and the context's deadline error", name, got, err)
		}
	}
}

// A date that cannot be filled in for a reason of the message's own (the
// read fails, the context still good) is left empty, and the page is an
// answer all the same: best effort, as before.
func TestEnvelopesKeepARowWhoseDateCannotBeFilledIn(t *testing.T) {
	c := newScriptClient(t, dateless("echo gone >&2; exit 1"))
	got, err := c.Envelopes(context.Background(), "a", "INBOX", 1, 25)
	if err != nil || len(got) != 1 || got[0].Date != "" {
		t.Errorf("got %v, %v; want the one row, undated, and no error", got, err)
	}
}
