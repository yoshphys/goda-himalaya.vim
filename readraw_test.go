package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// newSlowFlagPlugin builds a plugin whose himalaya appends its arguments
// to a log and then takes {delay} to answer, failing `flag` when
// {flagFails}. It returns the plugin and the log's path.
func newSlowFlagPlugin(t *testing.T, delay string, flagFails bool) (plugin, string) {
	t.Helper()
	dir := t.TempDir()
	log := filepath.Join(dir, "calls.log")
	fail := "0"
	if flagFails {
		fail = "1"
	}
	script := filepath.Join(dir, "fake-himalaya.sh")
	body := `#!/bin/sh
sleep ` + delay + `
echo "$*" >> "` + log + `"
case "$*" in
  *flag*) exit ` + fail + ` ;;
esac
echo '""'
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	p := plugin{client: himalayacli.Client{Bin: script}, cache: newCache(),
		bodies: newBodyCache(), bg: context.Background()}
	return p, log
}

// waitForLog waits until the log holds a line containing every one of
// {words}, failing the test after a few seconds.
func waitForLog(t *testing.T, log string, words ...string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		data, _ := os.ReadFile(log)
		for _, line := range strings.Split(string(data), "\n") {
			all := line != ""
			for _, w := range words {
				all = all && strings.Contains(line, w)
			}
			if all {
				return
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	data, _ := os.ReadFile(log)
	t.Fatalf("no call with %q; calls:\n%s", words, data)
}

// A body already cached answers a read that marks it seen at once: the
// mark, a himalaya call of its own, runs after. Waiting for it made a
// prefetched unseen message as slow to preview as one never fetched.
func TestReadRawCachedMarkSeenAnswersAtOnce(t *testing.T) {
	p, log := newSlowFlagPlugin(t, "1", false)
	p.bodies.set("acct", "INBOX", "7", "raw bytes")
	start := time.Now()
	raw, err := p.readRaw(context.Background(), "acct", "INBOX", "7", true)
	if err != nil || raw != "raw bytes" {
		t.Fatalf("readRaw = %q, %v", raw, err)
	}
	if took := time.Since(start); took > 500*time.Millisecond {
		t.Fatalf("readRaw took %v, waiting for the mark", took)
	}
	waitForLog(t, log, "flag", "seen", "7")
}

// A mark that fails falls back to a read that marks the message seen, as
// a cache miss would have.
func TestReadRawCachedMarkSeenFallsBackToRead(t *testing.T) {
	p, log := newSlowFlagPlugin(t, "0", true)
	p.bodies.set("acct", "INBOX", "7", "raw bytes")
	if _, err := p.readRaw(context.Background(), "acct", "INBOX", "7", true); err != nil {
		t.Fatal(err)
	}
	waitForLog(t, log, "flag", "7")
	waitForLog(t, log, "message", "7")
}

// Without markSeen a cached body asks himalaya nothing.
func TestReadRawCachedWithoutMarkSeenCallsNothing(t *testing.T) {
	p, log := newSlowFlagPlugin(t, "0", false)
	p.bodies.set("acct", "INBOX", "7", "raw bytes")
	if _, err := p.readRaw(context.Background(), "acct", "INBOX", "7", false); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if _, err := os.Stat(log); err == nil {
		data, _ := os.ReadFile(log)
		t.Fatalf("himalaya was called:\n%s", data)
	}
}
