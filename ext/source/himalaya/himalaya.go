// Package himalaya is a goda-cmp source completing a recipient in a
// goda-himalaya compose buffer (filetype goda-himalaya-compose): in its
// To, Cc and Bcc fields, the addresses of the mail goda-himalaya's
// full-text index holds, those one has written to first. It asks the Vim
// side, goda_himalaya#draft#complete_addresses(), which also backs the
// compose buffer's own 'omnifunc'; goda-himalaya.vim must be on
// 'runtimepath', and its index built (auto_index, or gI).
//
// The items are asked for again on every keystroke (Incomplete): the
// addresses are found by what is typed so far -- anywhere in the address
// or the name -- and come best first, not filtered from a fixed list. So
// give the source no matchers and no sorters of its own (SourceOption's
// Matchers and Sorters, each an empty list): a matcher on the start of
// the word would drop "Alice <alice@example.com>" for "alice@", and a
// sorter undo the ranking. What is typed is everything after the field's
// last comma (CompletePosition), not just the word under the cursor, so
// the list stays up across an address's "@" and dots. Menu is left for SourceOption.Mark to set, as most goda-cmp-ext
// sources do; Kind says how often one wrote to the address ("sent 2").
package himalaya

import (
	"context"
	"strings"

	"github.com/Shougo/goda-cmp.vim/cmp"
	"github.com/Shougo/goda.vim/sdk"
)

// Filetype is the compose buffer's filetype, the only one completed in.
const Filetype = "goda-himalaya-compose"

// answer is goda_himalaya#draft#complete_addresses()'s result.
type answer struct {
	// Start is the byte offset in the input where the completed text
	// begins, -1 when the cursor is not in an address field.
	Start int `json:"start"`
	Items []struct {
		Word string `json:"word"`
		Abbr string `json:"abbr"`
		Menu string `json:"menu"`
		Info string `json:"info"`
	} `json:"items"`
}

// source is the "himalaya" source; it keeps nothing between requests.
type source struct{}

// New returns the source, named "himalaya".
func New() cmp.Source { return source{} }

// Name is the name the source is configured by.
func (source) Name() string { return "himalaya" }

// applies reports whether c is insert mode in a compose buffer, the only
// place a recipient is completed.
func applies(c *cmp.Context) bool {
	return c.Filetype == Filetype && (c.Mode == "" || c.Mode == "i")
}

// addressStart is where the address being typed starts in input, the
// text of a line before the cursor: past the last comma and the blanks
// after it, as the Vim side's own s:address_start() has it.
func addressStart(input string) int {
	i := strings.LastIndexByte(input, ',') + 1
	for i < len(input) && (input[i] == ' ' || input[i] == '\t') {
		i++
	}
	return i
}

// CompletePosition makes the engine count the whole address typed so
// far as the completed text (cmp.CompletePositioner), where its default,
// the word under the cursor, ends at every "@" and ".": -1 outside a
// compose buffer, so that Gather is not asked there. Whether the line is
// an address field at all is left to Gather, which has to ask Vim.
func (source) CompletePosition(_ context.Context, _ sdk.Host, c *cmp.Context) int {
	if !applies(c) {
		return -1
	}
	return addressStart(c.Input)
}

// Gather asks goda_himalaya#draft#complete_addresses() for the addresses
// matching what is typed in an address field, and answers nothing
// anywhere else.
func (source) Gather(ctx context.Context, h sdk.Host, c *cmp.Context) (cmp.Gathered, error) {
	none := cmp.Gathered{Start: c.KeywordStart()}
	if !applies(c) {
		return none, nil
	}
	v, err := h.Call(ctx, "goda_himalaya#draft#complete_addresses", c.Lnum, c.Input)
	if err != nil {
		return none, err
	}
	var a answer
	if err := sdk.Decode(v, &a); err != nil {
		return none, err
	}
	if a.Start < 0 || a.Start > len(c.Input) {
		return none, nil
	}
	items := make([]cmp.Item, 0, len(a.Items))
	for _, it := range a.Items {
		items = append(items, cmp.Item{
			Word: it.Word,
			Abbr: it.Abbr,
			Kind: it.Menu,
			Info: it.Info,
			Dup:  1,
		})
	}
	return cmp.Gathered{Start: a.Start, Items: items, Incomplete: true}, nil
}

var (
	_ cmp.Source             = source{}
	_ cmp.CompletePositioner = source{}
)
