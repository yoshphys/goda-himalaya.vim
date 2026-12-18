package main

import (
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
	"github.com/yoshphys/goda-himalaya.vim/imapwire"
	"github.com/yoshphys/goda-himalaya.vim/mailmime"
)

// Indexing an IMAP mailbox (syncMailbox) fetches only what the index
// needs: for each message, its header and its text parts, never its
// attachments, whose names come from its MIME structure instead. On a
// mailbox where most of the bytes are attachments that is a small
// fraction of the whole: one IMAP session lists every UID, one fetches a
// chunk's structure, and one `imap raw` session fetches a batch's text,
// without marking anything seen (EXAMINE opens the mailbox read-only,
// and BODY.PEEK leaves \Seen alone).
//
// How far it got is kept in the index (fulltext.SyncState), so a run
// picks up where the last stopped: new mail above the range covered,
// ids that failed before, then older mail below it, newest first, until
// the mailbox's oldest message.

const (
	// syncChunk is how many messages one structure fetch covers, and one
	// index write holds.
	syncChunk = 200
	// rawBatchMessages and rawBatchBytes bound one `imap raw` session:
	// how many messages, and about how many bytes of answer.
	rawBatchMessages = 100
	rawBatchBytes    = 4 << 20
	// partCap is how much of one text part is fetched, the rest of an
	// enormous one being left on the server (the index keeps at most
	// that much of a body anyway).
	partCap = 256 << 10
	// plainEnough is how many bytes of text/plain parts make a message's
	// text/html parts unneeded: below it, the plain text may be just a
	// stub pointing at the HTML, which is fetched too.
	plainEnough = 1024
	// runBytes bounds what one run fetches. Past it the run stops, its
	// progress saved, and the next run goes on: a provider's daily
	// download limit (Gmail's is 2.5 GB) is not spent in one go.
	runBytes = 1 << 30
	// headerEstimate is what a message's header is guessed to weigh, for
	// sizing a batch before it is fetched.
	headerEstimate = 4 << 10
)

// indexMailbox indexes mailbox: by syncMailbox on an IMAP account, else
// by reading each message whole (indexMailboxByRead). The caller must
// already own the run (store.TryStart returned true); indexMailbox ends
// it, with Running false, whatever happens.
func indexMailbox(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string) {
	status, err := client.IMAPStatus(ctx, account, mailbox)
	if err != nil || status.UIDValidity == 0 {
		// No IMAP backend for this account (or no answer at all, which
		// the fallback reports the same way it always has).
		indexMailboxByRead(ctx, client, store, account, mailbox)
		return
	}
	syncMailbox(ctx, client, store, account, mailbox, status)
}

// syncMailbox brings mailbox's index up to date with the server, as the
// comment at the top of this file describes, given its {status}.
func syncMailbox(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string, status himalayacli.IMAPStatus) {
	st := fulltext.Status{Running: true}
	defer func() {
		st.Running = false
		store.SetStatus(account, mailbox, st)
	}()
	fail := func(err error) {
		if ctx.Err() == nil {
			st.Error = err.Error()
		}
	}

	state, ok, err := store.SyncState(account, mailbox)
	if err != nil {
		fail(err)
		return
	}
	if ok && state.UIDValidity != status.UIDValidity {
		// Renumbered: every id indexed may now name another message.
		if err := store.DeleteMailbox(account, mailbox); err != nil {
			fail(err)
			return
		}
		ok = false
	}
	if !ok {
		state = fulltext.SyncState{UIDValidity: status.UIDValidity}
	}

	uids, err := client.IMAPUIDs(ctx, account, mailbox)
	if err != nil {
		fail(err)
		return
	}
	present := make(map[uint64]bool, len(uids))
	for _, u := range uids {
		present[u] = true
	}

	// Messages expunged since (by another client, say): out of the index.
	indexed, err := store.IDs(account, mailbox)
	if err != nil {
		fail(err)
		return
	}
	var gone []string
	for _, id := range indexed {
		if u, err := strconv.ParseUint(id, 10, 64); err != nil || !present[u] {
			gone = append(gone, id)
		}
	}
	if err := store.DeleteIDs(account, mailbox, gone); err != nil {
		fail(err)
		return
	}

	var newer, retry, older []uint64
	failed := map[uint64]bool{}
	for _, id := range state.Failed {
		if u, err := strconv.ParseUint(id, 10, 64); err == nil && present[u] {
			failed[u] = true
		}
	}
	for _, u := range uids {
		switch {
		case failed[u]:
			retry = append(retry, u)
		case state.High > 0 && u > state.High:
			newer = append(newer, u)
		case !state.Done && (state.Low == 0 || u < state.Low):
			older = append(older, u)
		}
	}
	slices.Reverse(older) // newest first
	st.Total = len(newer) + len(retry) + len(older)
	store.SetStatus(account, mailbox, st)

	r := &syncRun{ctx: ctx, client: client, store: store, account: account, mailbox: mailbox, st: &st}
	save := func() bool {
		state.Failed = state.Failed[:0]
		for u := range failed {
			state.Failed = append(state.Failed, strconv.FormatUint(u, 10))
		}
		slices.Sort(state.Failed)
		if err := store.SetSyncState(account, mailbox, state); err != nil {
			fail(err)
			return false
		}
		return true
	}
	// step indexes one chunk, records what failed, and reports whether
	// to go on.
	step := func(chunk []uint64) error {
		bad, err := r.indexChunk(chunk)
		if err != nil {
			return err
		}
		for _, u := range chunk {
			delete(failed, u)
		}
		for _, u := range bad {
			failed[u] = true
		}
		return nil
	}

	// New mail, oldest first, so High can rise chunk by chunk with
	// nothing left below it.
	for chunk := range slices.Chunk(newer, syncChunk) {
		if !r.canGoOn() {
			break
		}
		if err := step(chunk); err != nil {
			fail(err)
			save()
			return
		}
		state.High = chunk[len(chunk)-1]
		if !save() {
			return
		}
	}
	for chunk := range slices.Chunk(retry, syncChunk) {
		if !r.canGoOn() {
			break
		}
		if err := step(chunk); err != nil {
			fail(err)
			save()
			return
		}
		if !save() {
			return
		}
	}
	// Older mail, newest first: Low falls chunk by chunk.
	for chunk := range slices.Chunk(older, syncChunk) {
		if !r.canGoOn() {
			break
		}
		if err := step(chunk); err != nil {
			fail(err)
			save()
			return
		}
		if state.High == 0 {
			state.High = chunk[0]
		}
		state.Low = chunk[len(chunk)-1]
		if !save() {
			return
		}
	}
	if r.canGoOn() {
		state.Done = true
		if state.High == 0 && len(uids) > 0 {
			state.High = uids[len(uids)-1]
		}
		save()
		return
	}
	if r.fetched >= runBytes && ctx.Err() == nil {
		st.Error = fmt.Sprintf("stopped after fetching %d MB in this run; index this mailbox again to go on", r.fetched>>20)
	}
}

// syncRun is one syncMailbox run's own state.
type syncRun struct {
	ctx              context.Context
	client           himalayacli.Client
	store            *fulltext.Store
	account, mailbox string
	st               *fulltext.Status
	fetched          int
}

func (r *syncRun) canGoOn() bool {
	return r.ctx.Err() == nil && r.fetched < runBytes
}

// indexChunk indexes the messages of {uids}, returning those that could
// not be: a message gone from the mailbox meanwhile is not among them.
// An error is for what stops the run (the server or the index out of
// reach), not one message.
func (r *syncRun) indexChunk(uids []uint64) ([]uint64, error) {
	metas, err := r.client.IMAPFetchMeta(r.ctx, r.account, r.mailbox, uids)
	if err != nil {
		return nil, err
	}
	plans := make([]messagePlan, 0, len(metas))
	for _, m := range metas {
		plans = append(plans, planMessage(m))
	}
	var docs []fulltext.Doc
	var bad []uint64
	for _, batch := range batchPlans(plans) {
		got, failed, err := r.fetchBatch(batch)
		if err != nil {
			return nil, err
		}
		docs = append(docs, got...)
		bad = append(bad, failed...)
	}
	if err := r.store.IndexBatch(r.account, docs); err != nil {
		return nil, err
	}
	r.st.Indexed += len(docs)
	r.store.SetStatus(r.account, r.mailbox, *r.st)
	return bad, nil
}

// fetchBatch fetches one batch's header and text parts in one `imap raw`
// session, and turns each message into its index document.
func (r *syncRun) fetchBatch(batch []messagePlan) ([]fulltext.Doc, []uint64, error) {
	var cmd strings.Builder
	fmt.Fprintf(&cmd, "x0 EXAMINE %s\r\n", imapwire.QuoteMailbox(r.mailbox))
	for i, pm := range batch {
		fmt.Fprintf(&cmd, "x%d UID FETCH %d (%s)\r\n", i+1, pm.uid, pm.fetchItems())
	}
	out, err := r.client.IMAPRaw(r.ctx, r.account, cmd.String())
	if err != nil {
		return nil, nil, err
	}
	r.fetched += len(out)
	fetched, done, err := imapwire.Parse(out)
	if err != nil {
		// Unreadable as a whole: none of the batch is lost for good.
		bad := make([]uint64, len(batch))
		for i, pm := range batch {
			bad[i] = pm.uid
		}
		return nil, bad, nil
	}
	if c := done["x0"]; c.Status != "OK" {
		return nil, nil, fmt.Errorf("opening %s: %s %s", r.mailbox, c.Status, c.Text)
	}
	var docs []fulltext.Doc
	var bad []uint64
	for i, pm := range batch {
		items, ok := fetched[pm.uid]
		if !ok {
			if done[fmt.Sprintf("x%d", i+1)].Status != "OK" {
				bad = append(bad, pm.uid)
			}
			// Answered OK with nothing: expunged meanwhile.
			continue
		}
		doc, ok := pm.doc(r.account, r.mailbox, items)
		if !ok {
			bad = append(bad, pm.uid)
			continue
		}
		docs = append(docs, doc)
	}
	return docs, bad, nil
}

// messagePlan is what to fetch of one message, from its structure.
type messagePlan struct {
	uid uint64
	// single is whether the message is one part, not multipart: its
	// only part is section 1, described by the message's own header.
	single      bool
	parts       []textPart
	attachments []string
	envelope    *himalayacli.FetchedEnvelope
}

type textPart struct {
	section string
	html    bool
	size    uint64
}

// planMessage reads m's structure: its attachments' names, and which
// text parts to fetch -- the text/plain ones, and the text/html ones too
// when the plain ones are not enough to stand on their own
// (plainEnough). A forwarded message (message/rfc822) inside is not
// looked into.
func planMessage(m himalayacli.FetchedMessage) messagePlan {
	pm := messagePlan{uid: m.UID, envelope: m.Envelope}
	var all []textPart
	var walk func(p *himalayacli.BodyPart, section string, top bool)
	walk = func(p *himalayacli.BodyPart, section string, top bool) {
		ct := strings.ToLower(p.ContentType)
		if strings.HasPrefix(ct, "multipart/") {
			for i := range p.Parts {
				s := strconv.Itoa(i + 1)
				if section != "" {
					s = section + "." + s
				}
				walk(&p.Parts[i], s, false)
			}
			return
		}
		if top {
			section = "1"
			pm.single = true
		}
		if p.Name != nil && *p.Name != "" {
			pm.attachments = append(pm.attachments, *p.Name)
			return
		}
		if ct == "text/plain" || ct == "text/html" {
			var size uint64
			if p.Size != nil {
				size = *p.Size
			}
			all = append(all, textPart{section: section, html: ct == "text/html", size: size})
		}
	}
	if m.Structure != nil {
		walk(m.Structure, "", true)
	}
	var plain uint64
	for _, p := range all {
		if !p.html {
			plain += p.size
		}
	}
	for _, p := range all {
		if !p.html || plain < plainEnough {
			pm.parts = append(pm.parts, p)
		}
	}
	return pm
}

// estimate is about how many bytes fetching pm's items brings back.
func (pm messagePlan) estimate() int {
	n := headerEstimate
	for _, p := range pm.parts {
		n += int(min(p.size, partCap)) + 256
	}
	return n
}

// fetchItems is pm's FETCH items: the header, and each text part (its
// first partCap bytes) with its own MIME header.
func (pm messagePlan) fetchItems() string {
	items := []string{"BODY.PEEK[HEADER]"}
	for _, p := range pm.parts {
		if !pm.single {
			items = append(items, "BODY.PEEK["+p.section+".MIME]")
		}
		items = append(items, fmt.Sprintf("BODY.PEEK[%s]<0.%d>", p.section, partCap))
	}
	return strings.Join(items, " ")
}

// doc is pm's index document from its fetched {items}; false when its
// header is missing or unreadable.
func (pm messagePlan) doc(account, mailbox string, items map[string][]byte) (fulltext.Doc, bool) {
	header, ok := items["HEADER"]
	if !ok || header == nil {
		return fulltext.Doc{}, false
	}
	h, err := mailmime.ParseHeader(string(header))
	if err != nil {
		return fulltext.Doc{}, false
	}
	var plain, html []string
	for _, p := range pm.parts {
		body := items[p.section]
		if len(body) == 0 {
			continue
		}
		mimeHeader := header
		if !pm.single {
			mimeHeader = items[p.section+".MIME"]
		}
		text, _ := mailmime.DecodePart(string(mimeHeader), body)
		if p.html {
			html = append(html, text)
		} else {
			plain = append(plain, text)
		}
	}
	subject := h.Subject
	if subject == "" && pm.envelope != nil {
		subject = pm.envelope.Subject
	}
	return fulltext.Doc{
		Account:     account,
		Mailbox:     mailbox,
		ID:          strconv.FormatUint(pm.uid, 10),
		MessageID:   h.MessageID,
		Subject:     subject,
		From:        h.From,
		To:          h.To,
		Cc:          h.Cc,
		Date:        h.Date,
		Attachments: pm.attachments,
		Body:        mailmime.TextFromParts(strings.Join(plain, "\n"), strings.Join(html, "\n")),
	}, true
}

// batchPlans splits plans into `imap raw` sessions of at most
// rawBatchMessages messages and, but for a single message bigger than
// that on its own, about rawBatchBytes.
func batchPlans(plans []messagePlan) [][]messagePlan {
	var out [][]messagePlan
	var cur []messagePlan
	size := 0
	for _, pm := range plans {
		est := pm.estimate()
		if len(cur) > 0 && (len(cur) >= rawBatchMessages || size+est > rawBatchBytes) {
			out = append(out, cur)
			cur, size = nil, 0
		}
		cur = append(cur, pm)
		size += est
	}
	if len(cur) > 0 {
		out = append(out, cur)
	}
	return out
}
