package main

import (
	"slices"
	"time"

	"github.com/sahilm/fuzzy"
	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// MatchedEnvelope is one of findMatches's results: a UnifiedEnvelope plus
// where, if it was matched by subject/sender fuzzy matching, that match
// fell -- so the finder can highlight it. SubjectMatch/SenderMatch are
// byte offsets into Subject/Sender respectively (sahilm/fuzzy's own
// MatchedIndexes are byte offsets into the string it scored, Subject +
// " " + Sender, split back apart here), nil for a result that was not
// matched this way (a body-only or global hit).
type MatchedEnvelope struct {
	UnifiedEnvelope
	SubjectMatch []int `json:"subjectMatch"`
	SenderMatch  []int `json:"senderMatch"`
}

// unifiedFuzzyMatch scores envelopes (each already carrying its own
// account/mailbox) against query by subject/sender, reusing fuzzy.go's
// own envelopeSource/fuzzy.FindFrom unchanged: it is extracted into
// plain himalayacli.Envelope, scored, and the resulting match indices
// are used to pick back out of the original []UnifiedEnvelope (so each
// result keeps its account/mailbox), alongside where the match fell.
func unifiedFuzzyMatch(envelopes []UnifiedEnvelope, query string) []MatchedEnvelope {
	plain := make([]himalayacli.Envelope, len(envelopes))
	for i, e := range envelopes {
		plain[i] = e.Envelope
	}
	matches := fuzzy.FindFrom(query, envelopeSource(plain))
	out := make([]MatchedEnvelope, len(matches))
	for i, m := range matches {
		e := envelopes[m.Index]
		subjLen := len(e.Subject) // bytes: envelopeSource.String() is Subject+" "+Sender
		var subjectMatch, senderMatch []int
		for _, idx := range m.MatchedIndexes {
			switch {
			case idx < subjLen:
				subjectMatch = append(subjectMatch, idx)
			case idx == subjLen:
				// the separating space itself; not a real character.
			default:
				senderMatch = append(senderMatch, idx-subjLen-1)
			}
		}
		out[i] = MatchedEnvelope{UnifiedEnvelope: e, SubjectMatch: subjectMatch, SenderMatch: senderMatch}
	}
	return out
}

// globalLimit is how many hits a finder's global mode takes from each
// account's index: the newest that many.
const globalLimit = 500

// parsedDate is an RFC 3339 date, the zero time when it is not one.
func parsedDate(date string) time.Time {
	t, _ := time.Parse(time.RFC3339, date)
	return t
}

func envelopeKey(account, mailbox, id string) string {
	return account + "\x00" + mailbox + "\x00" + id
}

// findMatches ranks envelopes (each already carrying its own account/
// mailbox, the same shape goda_himalaya#bundle_more() uses) against query,
// for the finder (see goda-himalaya-finder): first a subject/sender fuzzy
// match among them (sahilm/fuzzy, see unifiedFuzzyMatch), then any other
// of envelopes whose body the full-text index already covers and
// matches (store.MatchDocs, restricted to exactly envelopes' own ids so
// a bleve top-N cutoff never hides a known one of them). With global, a
// third pass (store.MatchAccount) additionally searches every account's
// whole index, every mailbox of it, newest first, synthesizing a row
// (its Flags left nil: unknowable from the index alone, rendered as
// "unknown" by the caller rather than guessed either way) for a hit not
// among envelopes at all, one per Message-ID within an account.
// Duplicates (by account+mailbox+id) are kept only once, in that same
// order. An empty query returns envelopes as
// given, unranked, with no highlight.
//
// The second return value is the full-text index's own error, non-empty
// the moment EITHER pass above first fails to even reach it for one of
// envelopes' own (account, mailbox) pairs (e.g. another process
// holding its lock) -- subject/sender results still come back either
// way (that pass never touches the index at all), so a caller is free
// to keep showing them, just aware the body-match/global passes did not
// actually run for at least one pair. Never set for a pair the index
// simply had nothing for (not a failure); only the first such error is
// kept, one being enough to tell the caller "body search was not
// fully available for this query", the exact wording of which other
// pair(s) also failed adding nothing a caller would act on
// differently.
func findMatches(envelopes []UnifiedEnvelope, query string, global bool, store *fulltext.Store) ([]MatchedEnvelope, string) {
	if query == "" {
		out := make([]MatchedEnvelope, len(envelopes))
		for i, e := range envelopes {
			out[i] = MatchedEnvelope{UnifiedEnvelope: e}
		}
		return out, ""
	}
	var indexErr string
	rememberIndexErr := func(err error) {
		if indexErr == "" {
			indexErr = err.Error()
		}
	}

	out := unifiedFuzzyMatch(envelopes, query)
	seen := make(map[string]bool, len(out))
	for _, e := range out {
		seen[envelopeKey(e.Account, e.Mailbox, e.ID)] = true
	}

	// byPair's own group order follows envelopes' own order (the first
	// time each (account, mailbox) pair is seen in it), and so, in turn,
	// does the order groups are visited in below: a plain Go map (as
	// pairOrder's own insertion loop builds byPair into) iterates in an
	// unspecified, run-to-run-random order, which would otherwise make
	// which of this pass's hits ends up ranked where change from one
	// identical search to the next for no reason visible to whoever is
	// looking at the results.
	type pairKey struct{ account, mailbox string }
	byPair := map[pairKey][]UnifiedEnvelope{}
	byKey := map[string]UnifiedEnvelope{}
	var pairOrder []pairKey
	for _, e := range envelopes {
		byKey[envelopeKey(e.Account, e.Mailbox, e.ID)] = e
		if seen[envelopeKey(e.Account, e.Mailbox, e.ID)] {
			continue
		}
		pk := pairKey{e.Account, e.Mailbox}
		if _, ok := byPair[pk]; !ok {
			pairOrder = append(pairOrder, pk)
		}
		byPair[pk] = append(byPair[pk], e)
	}

	for _, pk := range pairOrder {
		group := byPair[pk]
		ids := make([]string, len(group))
		for i, e := range group {
			ids[i] = e.Mailbox + "/" + e.ID
		}
		hits, err := store.MatchDocs(group[0].Account, ids, query)
		if err != nil {
			rememberIndexErr(err)
			continue
		}
		for _, h := range hits {
			k := envelopeKey(group[0].Account, h.Mailbox, h.ID)
			if seen[k] {
				continue
			}
			if e, ok := byKey[k]; ok {
				seen[k] = true
				out = append(out, MatchedEnvelope{UnifiedEnvelope: e})
			}
		}
	}

	if global {
		// Every indexed mailbox of every account, newest first: where a
		// message is, or that it was ever loaded, is no longer needed to
		// find it.
		var found []MatchedEnvelope
		accounts, err := store.Accounts()
		if err != nil {
			rememberIndexErr(err)
		}
		for _, account := range accounts {
			hits, err := store.MatchAccount(account, query, globalLimit)
			if err != nil {
				rememberIndexErr(err)
				continue
			}
			// One message filed in several mailboxes (a Gmail label is
			// one) is one row: the one already shown if any is, else
			// the first.
			sameMessage := map[string]bool{}
			for _, h := range hits {
				if h.MessageID != "" && seen[envelopeKey(account, h.Mailbox, h.ID)] {
					sameMessage[h.MessageID] = true
				}
			}
			for _, h := range hits {
				k := envelopeKey(account, h.Mailbox, h.ID)
				if seen[k] || (h.MessageID != "" && sameMessage[h.MessageID]) {
					continue
				}
				seen[k] = true
				if h.MessageID != "" {
					sameMessage[h.MessageID] = true
				}
				// byKey already has the real envelope (with real Flags)
				// for anything in {envelopes}: that only failed to end
				// up in {seen} already if MatchDocs's own pass above
				// errored out for its pair, not because this one is
				// actually new. A synthesized row with Flags nil would
				// needlessly render it "unknown".
				if e, ok := byKey[k]; ok {
					found = append(found, MatchedEnvelope{UnifiedEnvelope: e})
					continue
				}
				found = append(found, MatchedEnvelope{UnifiedEnvelope: UnifiedEnvelope{
					Envelope: himalayacli.Envelope{
						ID:      h.ID,
						Subject: h.Subject,
						Sender:  h.From,
						Date:    h.Date,
						Flags:   nil,
					},
					Account: account,
					Mailbox: h.Mailbox,
				}})
			}
		}
		// Newest first across accounts too: each account's hits come
		// sorted, but one after another.
		// A date that does not parse counts as the oldest.
		slices.SortStableFunc(found, func(a, b MatchedEnvelope) int {
			return parsedDate(b.Date).Compare(parsedDate(a.Date))
		})
		out = append(out, found...)
	}

	return out, indexErr
}
