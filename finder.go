package main

import (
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

func envelopeKey(account, mailbox, id string) string {
	return account + "\x00" + mailbox + "\x00" + id
}

// findMatches ranks envelopes (each already carrying its own account/
// mailbox, the same shape goda_himalaya#mailbox_view() uses) against query,
// for the finder (see goda-himalaya-finder): first a subject/sender fuzzy
// match among them (sahilm/fuzzy, see unifiedFuzzyMatch), then any other
// of envelopes whose body the full-text index already covers and
// matches (store.MatchDocs, restricted to exactly envelopes' own ids so
// a bleve top-N cutoff never hides a known one of them). With global, a
// third pass (store.MatchBodyInMailbox) additionally reaches into each
// (account, mailbox) pair's whole indexed history, synthesizing a row
// (its Flags left nil: unknowable from the index alone, rendered as
// "unknown" by the caller rather than guessed either way) for a hit not
// among envelopes at all. Duplicates (by account+mailbox+id) are kept
// only once, in that same order. An empty query returns envelopes as
// given, unranked, with no highlight.
//
// The second return value is the full-text index's own error, non-empty
// the moment EITHER pass above first fails to even reach it for one of
// envelopes' own (account, mailbox) pairs (e.g. A-4: another process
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
		var pairsDone []pairKey
		seenPair := map[pairKey]bool{}
		for _, e := range envelopes {
			pk := pairKey{e.Account, e.Mailbox}
			if seenPair[pk] {
				continue
			}
			seenPair[pk] = true
			pairsDone = append(pairsDone, pk)
		}
		for _, pk := range pairsDone {
			// How many of this pair's own envelopes the passes above
			// already matched (and so would filter right back out
			// below): asking the index for only as many hits as there
			// are unmatched envelopes left in {envelopes} for this pair
			// would systematically under-count whenever some of the
			// index's own top hits for {query} are ones already seen,
			// silently crowding out hits this pass exists to surface
			// that would otherwise have made the cut.
			alreadySeen := 0
			for _, e := range envelopes {
				if e.Account == pk.account && e.Mailbox == pk.mailbox &&
					seen[envelopeKey(e.Account, e.Mailbox, e.ID)] {
					alreadySeen++
				}
			}
			limit := 500 + alreadySeen
			hits, err := store.MatchBodyInMailbox(pk.account, pk.mailbox, query, limit)
			if err != nil {
				rememberIndexErr(err)
				continue
			}
			for _, h := range hits {
				k := envelopeKey(pk.account, h.Mailbox, h.ID)
				if seen[k] {
					continue
				}
				seen[k] = true
				// byKey already has the real envelope (with real
				// Flags) for anything in {envelopes}: that only failed
				// to end up in {seen} already if MatchDocs's own pass
				// above errored out (and `continue`d) for this pair,
				// not because this one is actually new. Synthesizing a
				// Flags: nil row for it instead would needlessly
				// render it "unknown" in place of the real flags
				// already on hand.
				if e, ok := byKey[k]; ok {
					out = append(out, MatchedEnvelope{UnifiedEnvelope: e})
					continue
				}
				out = append(out, MatchedEnvelope{UnifiedEnvelope: UnifiedEnvelope{
					Envelope: himalayacli.Envelope{
						ID:      h.ID,
						Subject: h.Subject,
						Sender:  h.From,
						Date:    h.Date,
						Flags:   nil,
					},
					Account: pk.account,
					Mailbox: h.Mailbox,
				}})
			}
		}
	}

	return out, indexErr
}
