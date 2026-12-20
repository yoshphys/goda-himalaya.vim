package himalaya

import (
	"context"
	"reflect"
	"testing"

	"github.com/Shougo/goda-cmp.vim/cmp"
	"github.com/Shougo/goda-cmp.vim/cmp/cmptest"
)

// host answers goda_himalaya#draft#complete_addresses() with {reply},
// recording what it was asked.
func host(reply any, asked *[]any) *cmptest.Host {
	return &cmptest.Host{Funcs: map[string]func(...any) (any, error){
		"goda_himalaya#draft#complete_addresses": func(a ...any) (any, error) {
			*asked = a
			return reply, nil
		},
	}}
}

func TestGatherInAnAddressField(t *testing.T) {
	var asked []any
	h := host(map[string]any{
		"start": 17,
		"items": []any{map[string]any{
			"word": "Alice <alice@example.com>", "abbr": "Alice <alice@example.com>",
			"menu": "sent 2", "info": "alice@example.com\nwritten to 2, seen 1",
		}},
		"complete": true,
	}, &asked)
	c := &cmp.Context{Filetype: Filetype, Mode: "i", Lnum: 2, Input: "bob@example.com, al"}
	g, err := New().Gather(context.Background(), h, c)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(asked, []any{2, "bob@example.com, al"}) {
		t.Errorf("asked %v", asked)
	}
	want := []cmp.Item{{Word: "Alice <alice@example.com>", Abbr: "Alice <alice@example.com>",
		Kind: "sent 2", Info: "alice@example.com\nwritten to 2, seen 1", Dup: 1}}
	if g.Start != 17 || !g.Incomplete || !reflect.DeepEqual(g.Items, want) {
		t.Errorf("got %+v", g)
	}
}

// Outside an address field, or another filetype, or the command line:
// nothing, and Vim is not asked unless it has to be.
func TestGatherElsewhere(t *testing.T) {
	var asked []any
	h := host(map[string]any{"start": -1, "items": []any{}, "complete": true}, &asked)
	for _, c := range []*cmp.Context{
		{Filetype: Filetype, Mode: "i", Lnum: 6, Input: "alice"},
		{Filetype: "text", Mode: "i", Lnum: 2, Input: "alice"},
		{Filetype: Filetype, Mode: "c", Input: "alice"},
	} {
		asked = nil
		g, err := New().Gather(context.Background(), h, c)
		if err != nil || len(g.Items) != 0 || g.Start != c.KeywordStart() {
			t.Errorf("%+v: got %+v, %v", c, g, err)
		}
		if (c.Filetype != Filetype || c.Mode == "c") && asked != nil {
			t.Errorf("%+v: Vim was asked", c)
		}
	}
}

// The completed text is the whole address typed so far, after the last
// comma and its blanks, where the word under the cursor would end at the
// "@"; nothing outside a compose buffer or on the command line.
func TestCompletePosition(t *testing.T) {
	p := New().(cmp.CompletePositioner)
	for _, tc := range []struct {
		c    cmp.Context
		want int
	}{
		{cmp.Context{Filetype: Filetype, Mode: "i", Input: "bob@example.com, alice@"}, 17},
		{cmp.Context{Filetype: Filetype, Mode: "i", Input: "alice@example."}, 0},
		{cmp.Context{Filetype: Filetype, Mode: "i", Input: "a@example.com,\t "}, 16},
		{cmp.Context{Filetype: Filetype, Input: "  \u5c71\u7530, al"}, 10},
		{cmp.Context{Filetype: Filetype, Mode: "i", Input: ""}, 0},
		{cmp.Context{Filetype: "text", Mode: "i", Input: "alice@"}, -1},
		{cmp.Context{Filetype: Filetype, Mode: "c", Input: "alice@"}, -1},
	} {
		if got := p.CompletePosition(context.Background(), nil, &tc.c); got != tc.want {
			t.Errorf("CompletePosition(%q, %q, %q) = %d, want %d", tc.c.Filetype, tc.c.Mode, tc.c.Input, got, tc.want)
		}
	}
}
