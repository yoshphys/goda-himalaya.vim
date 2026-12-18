package main

import (
	"context"
	"fmt"

	"github.com/Shougo/goda.vim/sdk"
)

// asyncResult is what async pushes back once the method it ran finishes:
// that method's own answer, or the error it failed with.
type asyncResult struct {
	Result any    `json:"result"`
	Error  string `json:"error"`
}

// async runs another of this plugin's own methods in the background and
// returns at once (true), so that Vim is not held up while it runs. Once
// the method finishes, {callback}({token}, {result, error}) is called the
// way every other background answer is (see searchAsync).
//
// Any method can be run this way, with exactly the arguments it takes
// when called directly ({args}), so an operation needs no asynchronous
// twin of its own to be started from Vim without waiting for it. It runs
// under the plugin's background context rather than this request's,
// which is over as soon as this returns.
//
// {timeoutSec} (optional, default 0: none) bounds how long the method may
// run: once it passes, the method's context is cancelled (killing any
// himalaya process it started) and the callback is told it timed out.
//
// Fails at once, rather than in the background, for a method that does
// not exist; "async" itself is refused, which would only ever add a
// goroutine.
func (p plugin) async(ctx context.Context, h sdk.Host, callback string, token any, method string, args []any, timeoutOpt sdk.Opt[int]) (any, error) {
	if method == "async" {
		return nil, fmt.Errorf("async: cannot run async itself")
	}
	handler, ok := p.Handlers()[method]
	if !ok {
		return nil, fmt.Errorf("async: unknown method %q", method)
	}
	if args == nil {
		args = []any{}
	}
	timeout := timeoutOpt.Or(0)
	go func() {
		var result asyncResult
		runCtx, cancel := withTimeout(p.bg, timeout)
		defer cancel()
		value, err := handler(runCtx, h, args)
		if timedOut(runCtx) {
			err = timeoutError(timeout)
		}
		if err != nil {
			result.Error = err.Error()
		} else {
			result.Result = value
		}
		h.Notify(p.bg, callback, token, result)
	}()
	return true, nil
}
