package fulltext

import (
	"encoding/json"
	"fmt"

	"github.com/blevesearch/bleve/v2"
)

// SyncState is how far a mailbox has been indexed, kept in its account's
// index (see SetSyncState) so an indexing run can pick up where the last
// one stopped instead of walking the whole mailbox again. UIDs are IMAP
// UIDs, which himalaya's envelope ids are on an IMAP account.
//
// Indexing runs newest first: High rises as new mail is indexed, Low
// falls as older mail is, and every UID in [Low, High] that was in the
// mailbox then is indexed, but for Failed.
type SyncState struct {
	// UIDValidity is the mailbox's UIDVALIDITY when the rest was
	// recorded. A different one means the server renumbered the
	// mailbox: every id indexed for it may now name another message, so
	// the mailbox must be indexed again from nothing (DeleteMailbox).
	UIDValidity uint64 `json:"uidValidity"`
	// High is the highest UID indexed, 0 when none is.
	High uint64 `json:"high"`
	// Low is the lowest UID the run has reached, 0 when none.
	Low uint64 `json:"low"`
	// Done is whether Low reached the oldest message, or as far back as
	// the run was asked to go.
	Done bool `json:"done"`
	// Failed are ids within [Low, High] whose message could not be
	// fetched or parsed: what a later run should try again.
	Failed []string `json:"failed,omitempty"`
}

func syncStateKey(mailbox string) []byte {
	return []byte("goda_himalaya.sync/" + mailbox)
}

// SyncState returns mailbox's state as SetSyncState last left it, and
// whether there is one.
func (s *Store) SyncState(account, mailbox string) (SyncState, bool, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		return SyncState{}, false, err
	}
	defer release()
	raw, err := idx.GetInternal(syncStateKey(mailbox))
	if err != nil || raw == nil {
		return SyncState{}, false, err
	}
	var st SyncState
	if err := json.Unmarshal(raw, &st); err != nil {
		return SyncState{}, false, fmt.Errorf("reading %s's sync state: %w", mailbox, err)
	}
	return st, true, nil
}

// SetSyncState records mailbox's state.
func (s *Store) SetSyncState(account, mailbox string, st SyncState) error {
	raw, err := json.Marshal(st)
	if err != nil {
		return err
	}
	idx, release, err := s.acquire(account, true)
	if err != nil {
		return err
	}
	defer release()
	return idx.SetInternal(syncStateKey(mailbox), raw)
}

// idsPage is how many ids IDs and DeleteMailbox read from the index at a
// time.
const idsPage = 1000

// IDs returns the id of every message indexed for mailbox, in no
// particular order: what to compare with the server's own list to find
// messages expunged since (by another client, say).
func (s *Store) IDs(account, mailbox string) ([]string, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		return nil, err
	}
	defer release()
	return mailboxIDs(idx, mailbox)
}

func mailboxIDs(idx bleve.Index, mailbox string) ([]string, error) {
	in := bleve.NewTermQuery(mailbox)
	in.SetField(fieldMailbox)
	var out []string
	var after []string
	for {
		// SearchAfter, not a growing From: each page then costs the
		// same however deep into a large mailbox it is.
		req := bleve.NewSearchRequestOptions(in, idsPage, 0, false)
		req.Fields = []string{fieldID}
		req.SortBy([]string{"_id"})
		req.SearchAfter = after
		res, err := idx.Search(req)
		if err != nil {
			return nil, err
		}
		for _, hit := range res.Hits {
			out = append(out, fieldString(hit.Fields[fieldID]))
		}
		if len(res.Hits) < idsPage {
			return out, nil
		}
		after = []string{res.Hits[len(res.Hits)-1].ID}
	}
}

// DeleteMailbox removes every message indexed for mailbox, and its sync
// state: for a mailbox whose UIDVALIDITY changed, or that is gone.
func (s *Store) DeleteMailbox(account, mailbox string) error {
	idx, release, err := s.acquire(account, true)
	if err != nil {
		return err
	}
	defer release()
	ids, err := mailboxIDs(idx, mailbox)
	if err != nil {
		return err
	}
	for start := 0; start < len(ids); start += idsPage {
		b := idx.NewBatch()
		for _, id := range ids[start:min(start+idsPage, len(ids))] {
			b.Delete(docID(mailbox, id))
		}
		if err := idx.Batch(b); err != nil {
			return err
		}
	}
	return idx.DeleteInternal(syncStateKey(mailbox))
}

// DeleteIDs removes ids, in mailbox, from account's index in one write;
// ids never indexed are no error.
func (s *Store) DeleteIDs(account, mailbox string, ids []string) error {
	if len(ids) == 0 {
		return nil
	}
	idx, release, err := s.acquire(account, true)
	if err != nil {
		return err
	}
	defer release()
	b := idx.NewBatch()
	for _, id := range ids {
		b.Delete(docID(mailbox, id))
	}
	return idx.Batch(b)
}
