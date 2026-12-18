package main

import (
	"context"
	"errors"
	"fmt"
	"time"
)

// withTimeout is {parent} bounded to {sec} seconds, or {parent} as it is
// (with a no-op cancel) when {sec} is 0 or less. Bounding a background
// fetch is what keeps a himalaya process that hangs (a connection that
// never answers, typically right after waking from sleep) from holding
// its list "running" forever: exec.CommandContext kills the process once
// the bound passes.
func withTimeout(parent context.Context, sec int) (context.Context, context.CancelFunc) {
	if sec <= 0 {
		return parent, func() {}
	}
	return context.WithTimeout(parent, time.Duration(sec)*time.Second)
}

// timedOut is whether {ctx} ended because its own bound (withTimeout)
// passed, as opposed to being cancelled or not having ended at all.
func timedOut(ctx context.Context) bool {
	return errors.Is(ctx.Err(), context.DeadlineExceeded)
}

// timeoutError is what a fetch bounded to {sec} seconds reports once the
// bound has passed.
func timeoutError(sec int) error {
	return fmt.Errorf("no answer within %ds", sec)
}
