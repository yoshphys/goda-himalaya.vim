package main

import (
	"github.com/sahilm/fuzzy"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// envelopeSource adapts []himalayacli.Envelope to fuzzy.Source, so
// sahilm/fuzzy can score them directly against their subject and sender,
// without first copying each one into a separate string slice.
type envelopeSource []himalayacli.Envelope

func (s envelopeSource) String(i int) string { return s[i].Subject + " " + s[i].Sender }

func (s envelopeSource) Len() int { return len(s) }

// fuzzySearch scores envelopes against query (subject + sender, matched by
// sahilm/fuzzy), most relevant first. An empty query returns envelopes in
// their given order, unscored.
func fuzzySearch(envelopes []himalayacli.Envelope, query string) []himalayacli.Envelope {
	if query == "" {
		return envelopes
	}
	matches := fuzzy.FindFrom(query, envelopeSource(envelopes))
	out := make([]himalayacli.Envelope, len(matches))
	for i, m := range matches {
		out[i] = envelopes[m.Index]
	}
	return out
}
