package fulltext

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"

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
	// Tries is how many runs have failed each id of Failed.
	Tries map[string]int `json:"tries,omitempty"`
	// GaveUp are ids that failed in as many runs as a sync tries: no
	// longer fetched, only counted.
	GaveUp []string `json:"gaveUp,omitempty"`
	// Canary is the last message the sync fetched and indexed (0: none):
	// one the server is known able to return, to tell a server failing
	// from a message failing.
	Canary uint64 `json:"canary,omitempty"`
	// Spare is the canary before Canary, for when Canary is gone.
	Spare uint64 `json:"spare,omitempty"`
}

func syncStateKey(mailbox string) []byte {
	return []byte("goda_himalaya.sync/" + mailbox)
}

// SyncState returns mailbox's state as SetSyncState last left it, and
// whether there is one.
func (s *Store) SyncState(account, mailbox string) (SyncState, bool, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return SyncState{}, false, nil
		}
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
	s.syncedMu.Lock()
	defer s.syncedMu.Unlock()
	if err := updateSynced(idx, mailbox, true); err != nil {
		return err
	}
	return idx.SetInternal(syncStateKey(mailbox), raw)
}

// syncedKey lists, in the index's internal storage, every mailbox with a
// SyncState: bleve cannot list its internal keys itself.
var syncedKey = []byte("goda_himalaya.synced")

func syncedMailboxes(idx bleve.Index) ([]string, error) {
	raw, err := idx.GetInternal(syncedKey)
	if err != nil || raw == nil {
		return nil, err
	}
	var out []string
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, fmt.Errorf("reading the list of indexed mailboxes: %w", err)
	}
	return out, nil
}

func updateSynced(idx bleve.Index, mailbox string, add bool) error {
	list, err := syncedMailboxes(idx)
	if err != nil {
		return err
	}
	i := slices.Index(list, mailbox)
	switch {
	case add && i < 0:
		list = append(list, mailbox)
		slices.Sort(list)
	case !add && i >= 0:
		list = slices.Delete(list, i, i+1)
	default:
		return nil
	}
	raw, err := json.Marshal(list)
	if err != nil {
		return err
	}
	return idx.SetInternal(syncedKey, raw)
}

// Coverage is how much of one mailbox the index holds.
type Coverage struct {
	Account string `json:"account"`
	Mailbox string `json:"mailbox"`
	// Count is how many of its messages are indexed.
	Count uint64 `json:"count"`
	// Done is whether indexing has reached its oldest message.
	Done bool `json:"done"`
	// Oldest and Newest are the dates (RFC 3339) of the oldest and
	// newest message indexed, "" when none has a date.
	Oldest string `json:"oldest"`
	Newest string `json:"newest"`
}

// Coverage is every synced mailbox's Coverage, over every account with
// an index (Accounts).
func (s *Store) Coverage() ([]Coverage, error) {
	accounts, err := s.Accounts()
	if err != nil {
		return nil, err
	}
	var out []Coverage
	for _, account := range accounts {
		c, err := s.accountCoverage(account)
		if err != nil {
			return out, err
		}
		out = append(out, c...)
	}
	return out, nil
}

func (s *Store) accountCoverage(account string) ([]Coverage, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
		return nil, err
	}
	defer release()
	mailboxes, err := syncedMailboxes(idx)
	if err != nil {
		return nil, err
	}
	var out []Coverage
	for _, mailbox := range mailboxes {
		c := Coverage{Account: account, Mailbox: mailbox}
		if raw, err := idx.GetInternal(syncStateKey(mailbox)); err == nil && raw != nil {
			var st SyncState
			if json.Unmarshal(raw, &st) == nil {
				c.Done = st.Done
			}
		}
		in := bleve.NewTermQuery(mailbox)
		in.SetField(fieldMailbox)
		for _, order := range []string{fieldTime, "-" + fieldTime} {
			req := bleve.NewSearchRequestOptions(in, 1, 0, false)
			req.Fields = []string{fieldTime}
			req.SortBy([]string{order})
			res, err := idx.Search(req)
			if err != nil {
				return nil, err
			}
			c.Count = res.Total
			if len(res.Hits) > 0 {
				t := fieldString(res.Hits[0].Fields[fieldTime])
				if order == fieldTime {
					c.Oldest = t
				} else {
					c.Newest = t
				}
			}
		}
		out = append(out, c)
	}
	return out, nil
}

// Accounts are the accounts with an index under the base directory, in
// name order: none, and no error, before anything was ever indexed.
func (s *Store) Accounts() ([]string, error) {
	s.mu.Lock()
	base := s.baseDir
	s.mu.Unlock()
	if base == "" || !filepath.IsAbs(base) {
		return nil, fmt.Errorf("the full-text index has no base directory configured yet (got %q): see goda_himalaya#config()", base)
	}
	entries, err := os.ReadDir(base)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []string
	for _, e := range entries {
		if !e.IsDir() || !validAccountDirName(e.Name()) {
			continue
		}
		if _, err := os.Stat(indexDir(base, e.Name())); err == nil {
			out = append(out, e.Name())
		}
	}
	return out, nil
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
		if errors.Is(err, errNoIndex) {
			return nil, nil
		}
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
	s.syncedMu.Lock()
	defer s.syncedMu.Unlock()
	if err := updateSynced(idx, mailbox, false); err != nil {
		return err
	}
	return idx.DeleteInternal(syncStateKey(mailbox))
}

// DeleteIDs removes ids, in mailbox, from account's index in one write;
// ids never indexed are no error.
func (s *Store) DeleteIDs(account, mailbox string, ids []string) error {
	// Nothing to delete from an account with no index, and no index to
	// create for it.
	if len(ids) == 0 || !s.HasIndex(account) {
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
