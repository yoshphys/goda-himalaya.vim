package main

import (
	"context"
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
	p := plugin{bg: context.Background(), cache: newCache()}
	h := notifyHost{got: make(chan []any, 1)}
	ok, err := p.async(context.Background(), h, "Cb", "tok", method, args)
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
		if _, err := p.async(context.Background(), notifyHost{}, "Cb", nil, m, nil); err == nil {
			t.Errorf("async(%q) succeeded", m)
		}
	}
}
