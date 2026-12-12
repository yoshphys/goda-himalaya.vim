package main

import (
	"context"
	"testing"
)

func TestCancelGroupStartCancelsPreviousSameKey(t *testing.T) {
	g := newCancelGroup()
	ctx1, done1 := g.start(context.Background(), "k")
	defer done1()
	if ctx1.Err() != nil {
		t.Fatalf("ctx1 canceled before anything superseded it")
	}
	ctx2, done2 := g.start(context.Background(), "k")
	defer done2()
	if ctx1.Err() == nil {
		t.Errorf("starting a second operation for the same key did not cancel the first")
	}
	if ctx2.Err() != nil {
		t.Errorf("the newer operation must not be canceled by its own start()")
	}
}

func TestCancelGroupStartLeavesOtherKeysAlone(t *testing.T) {
	g := newCancelGroup()
	ctx1, done1 := g.start(context.Background(), "a")
	defer done1()
	ctx2, done2 := g.start(context.Background(), "b")
	defer done2()
	if ctx1.Err() != nil || ctx2.Err() != nil {
		t.Errorf("starting an operation for a different key must not cancel another key's own")
	}
}

// done() must release its own context's resources even when it finished
// normally (never superseded): otherwise every listMore/searchAsync/
// mailboxViewMore call leaks one child registration in its parent
// context (p.bg in production) for the rest of the process's life.
func TestCancelGroupDoneCancelsItsOwnContextEvenWhenNotSuperseded(t *testing.T) {
	g := newCancelGroup()
	ctx, done := g.start(context.Background(), "k")
	if ctx.Err() != nil {
		t.Fatalf("ctx canceled before done() ever ran")
	}
	done()
	if ctx.Err() == nil {
		t.Errorf("done() left its own context un-canceled; its resources leak in the parent forever")
	}
}

func TestCancelGroupDoneDoesNotClobberNewerEntry(t *testing.T) {
	g := newCancelGroup()
	_, done1 := g.start(context.Background(), "k")
	ctx2, done2 := g.start(context.Background(), "k")
	defer done2()
	// The first operation's own cleanup, running after a newer one has
	// already replaced it, must not cancel or unregister the newer one.
	done1()
	if ctx2.Err() != nil {
		t.Errorf("an older operation's done() canceled the newer one that superseded it")
	}
	// A third start for the same key must still cancel ctx2 (the newer
	// entry must still be registered, not wiped by done1()).
	ctx3, done3 := g.start(context.Background(), "k")
	defer done3()
	if ctx2.Err() == nil {
		t.Errorf("a third start() for the same key did not cancel the second")
	}
	if ctx3.Err() != nil {
		t.Errorf("the third operation must not be canceled by its own start()")
	}
}
