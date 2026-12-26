package himalayacli

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// newCapturingClient returns a Client whose own Bin is a throwaway
// shell script that, instead of actually running himalaya, just
// writes its own argv (one per line) to a file and exits 0 -- for
// tests that need to see the exact argv a Client method builds
// (moveOrCopy/Flag below have no args-only seam of their own to call
// directly the way accountMailboxArgs/draftArgs do). capturedArgs()
// reads that file back.
func newCapturingClient(t *testing.T) (*Client, func() []string) {
	t.Helper()
	dir := t.TempDir()
	capture := filepath.Join(dir, "capture.txt")
	script := filepath.Join(dir, "fake-himalaya.sh")
	body := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + capture + "\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return &Client{Bin: script}, func() []string {
		data, err := os.ReadFile(capture)
		if err != nil {
			t.Fatal(err)
		}
		return strings.Split(strings.TrimRight(string(data), "\n"), "\n")
	}
}

// The actual bug this guards against: himalaya's own CLI parser
// (clap) treats a flag's value as the start of ANOTHER flag once it
// begins with "-" -- confirmed against the real CLI (`--mailbox -Odd`
// fails with "unexpected argument '-O'", while `--mailbox=-Odd`
// does not) -- so every flag whose value can originate from a user
// (an address, a subject) or an IMAP server (a mailbox name) must be
// joined into one argument (--flag=value), never passed as two.

func TestAccountMailboxArgsJoinsFlagAndValue(t *testing.T) {
	got := accountMailboxArgs("-odd-account", "-Odd Mailbox")
	want := []string{"--account=-odd-account", "--mailbox=-Odd Mailbox"}
	assertArgsEqual(t, got, want)
}

func TestAccountMailboxArgsOmitsEmpty(t *testing.T) {
	got := accountMailboxArgs("", "")
	if len(got) != 0 {
		t.Errorf("both empty: want no args, got %q", got)
	}
}

func TestDraftArgsJoinsToCcBccSubject(t *testing.T) {
	d := DraftSend{
		Account: "-acct",
		Mode:    "compose",
		To:      []string{"-to@example.com"},
		Cc:      []string{"-cc@example.com"},
		Bcc:     []string{"-bcc@example.com"},
		Subject: "-1 on this",
		Attach:  []string{"/tmp/-a, b.pdf", "/tmp/c.png"},
		Body:    "hello",
	}
	args, cleanup, err := draftArgs(d, "sending")
	defer cleanup()
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"--account=-acct",
		"--to=-to@example.com",
		"--cc=-cc@example.com",
		"--bcc=-bcc@example.com",
		"--subject=-1 on this",
		"--attach=/tmp/-a, b.pdf",
		"--attach=/tmp/c.png",
	} {
		if !containsArg(args, want) {
			t.Errorf("args %q: missing %q", args, want)
		}
	}
	// --body-file's own value is always a fresh os.CreateTemp path
	// (never user-originated), so the two-argument form there is fine
	// as is -- just confirm it is still present at all.
	if !containsPrefix(args, "--body-file") {
		t.Errorf("args %q: missing --body-file", args)
	}
}

func TestMoveJoinsAccountFromToFlags(t *testing.T) {
	c, capturedArgs := newCapturingClient(t)
	if err := c.Move(context.Background(), "-acct", "-from box", "-to box", []string{"5"}); err != nil {
		t.Fatal(err)
	}
	args := capturedArgs()
	for _, want := range []string{"--account=-acct", "--from=-from box", "--to=-to box"} {
		if !containsArg(args, want) {
			t.Errorf("args %q: missing %q", args, want)
		}
	}
}

func TestFlagJoinsFlagNameValue(t *testing.T) {
	c, capturedArgs := newCapturingClient(t)
	if err := c.Flag(context.Background(), "acct", "box", true, []string{"-weird-flag"}, []string{"5"}); err != nil {
		t.Fatal(err)
	}
	args := capturedArgs()
	if !containsArg(args, "--flag=-weird-flag") {
		t.Errorf("args %q: missing --flag=-weird-flag", args)
	}
}

func assertArgsEqual(t *testing.T, got, want []string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("got %q, want %q", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("got %q, want %q", got, want)
		}
	}
}

func containsArg(args []string, want string) bool {
	for _, a := range args {
		if a == want {
			return true
		}
	}
	return false
}

func containsPrefix(args []string, prefix string) bool {
	for _, a := range args {
		if strings.HasPrefix(a, prefix) {
			return true
		}
	}
	return false
}
