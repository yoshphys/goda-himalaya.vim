package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Shougo/goda.vim/sdk"
)

// notifyHost records Notify calls on a channel; nothing else is used.
type notifyHost struct {
	sdk.Host
	got chan []any
}

func (h notifyHost) Notify(_ context.Context, fn string, args ...any) error {
	h.got <- append([]any{fn}, args...)
	return nil
}

func runAsync(t *testing.T, method string, args []any) asyncResult {
	t.Helper()
	return runAsyncWith(t, plugin{bg: context.Background(), cache: newCache()}, method, args, sdk.Opt[int]{})
}

func runAsyncWith(t *testing.T, p plugin, method string, args []any, timeout sdk.Opt[int]) asyncResult {
	t.Helper()
	h := notifyHost{got: make(chan []any, 1)}
	ok, err := p.async(context.Background(), h, "Cb", "tok", method, args, timeout)
	if err != nil || ok != true {
		t.Fatalf("async(%s) = %v, %v", method, ok, err)
	}
	select {
	case call := <-h.got:
		if call[0] != "Cb" || call[1] != "tok" {
			t.Fatalf("notified %v", call[:2])
		}
		return call[2].(asyncResult)
	case <-time.After(5 * time.Second):
		t.Fatal("no notification")
	}
	return asyncResult{}
}

// The method's own answer comes back through the callback, with its token.
func TestAsyncResult(t *testing.T) {
	res := runAsync(t, "parseDraft", []any{[]any{"To: a@example.com", "Subject: hi", "", "body"}})
	if res.Error != "" || res.Result == nil {
		t.Fatalf("got %+v", res)
	}
}

// A method that fails reports it through the callback, not the request.
func TestAsyncMethodError(t *testing.T) {
	res := runAsync(t, "parseDraft", []any{"not a list"})
	if res.Error == "" {
		t.Fatalf("got %+v, want an error", res)
	}
}

func TestAsyncRefusesUnknownAndItself(t *testing.T) {
	p := plugin{bg: context.Background(), cache: newCache()}
	for _, m := range []string{"nope", "async"} {
		if _, err := p.async(context.Background(), notifyHost{}, "Cb", nil, m, nil, sdk.Opt[int]{}); err == nil {
			t.Errorf("async(%q) succeeded", m)
		}
	}
}

// A method that outlives {timeoutSec} is cut short: its himalaya process
// is killed and the callback is told it timed out, instead of the answer
// never coming (a list left "running" for good).
func TestAsyncTimeout(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "himalaya")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nexec sleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	p := plugin{bg: context.Background(), cache: newCache()}
	p.client.Bin = bin
	start := time.Now()
	res := runAsyncWith(t, p, "list", []any{"a", "INBOX", 1, true, 0}, sdk.Opt[int]{Value: 1, Set: true})
	if !strings.Contains(res.Error, "no answer within 1s") {
		t.Fatalf("got %+v, want a timeout", res)
	}
	if took := time.Since(start); took > 4*time.Second {
		t.Fatalf("took %v for a 1s bound", took)
	}
}

// bundleNew's own {timeoutSec} does the same for a bundle: the answer is
// an error saying so, not silence (silence is for a superseded fetch).
func TestBundleNewTimeout(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "himalaya")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nexec sleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	p := plugin{bg: context.Background(), cache: newCache(), bodies: newBodyCache(), cancels: newCancelGroup()}
	p.client.Bin = bin
	h := notifyHost{got: make(chan []any, 1)}
	sources := []any{map[string]any{"account": "a", "mailbox": "INBOX"}}
	held := []any{[]any{"1"}}
	if _, err := p.bundleNew(context.Background(), h,
		[]any{"Cb", "tok", sources, held, false, "", 1, 1, 1}); err != nil {
		t.Fatal(err)
	}
	select {
	case call := <-h.got:
		res := call[2].(bundleNewResult)
		if !strings.Contains(res.Error, "no answer within 1s") {
			t.Fatalf("got %+v, want a timeout", res)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no notification")
	}
}
