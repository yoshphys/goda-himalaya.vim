package main

import (
	"context"
	"errors"
	"fmt"
	"maps"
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
// the mailbox's oldest message. A message that fails in maxTries runs is
// given up on, and counted as unreadable.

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
	// maxTries is how many runs a message may fail in before the sync
	// gives up on it.
	maxTries = 3
	// recheckEvery is how many failures of one chunk pass between two
	// checks of the server (see failOne).
	recheckEvery = 8
	// maxUnproven is how many messages of a chunk may fail, none of it
	// read and no canary known, before the run stops (counting them):
	// with nothing to tell the server from the messages, it goes on no
	// further than that.
	maxUnproven = 8
)

// indexMailbox indexes mailbox: by syncMailbox on an IMAP account, else
// by reading each message whole (indexMailboxByRead). The caller must
// already own the run (store.TryStart returned true); indexMailbox ends
// it, with Running false, whatever happens.
func indexMailbox(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string, retryGaveUp bool) {
	stop := func(err error) {
		st := fulltext.Status{}
		if ctx.Err() == nil {
			st.Error = err.Error()
		}
		store.SetStatus(account, mailbox, st)
	}
	imap, err := hasIMAP(ctx, client, account)
	if err != nil {
		stop(err)
		return
	}
	if !imap {
		indexMailboxByRead(ctx, client, store, account, mailbox)
		return
	}
	// An IMAP account whose server does not answer now stops here: it
	// never falls back to reading whole messages, attachments and all.
	status, err := client.IMAPStatus(ctx, account, mailbox)
	if err != nil {
		stop(err)
		return
	}
	if status.UIDValidity == 0 {
		stop(fmt.Errorf("the server reports no UIDVALIDITY for %s", mailbox))
		return
	}
	syncMailbox(ctx, client, store, account, mailbox, status, retryGaveUp)
}

// hasIMAP reports whether account's backends, as himalaya's config
// declares them, include IMAP.
func hasIMAP(ctx context.Context, client himalayacli.Client, account string) (bool, error) {
	accounts, err := client.Accounts(ctx)
	if err != nil {
		return false, err
	}
	for _, a := range accounts {
		if a.Name == account {
			return slices.Contains(a.Backends, "imap"), nil
		}
	}
	return false, fmt.Errorf("no account %q in himalaya's config", account)
}

// syncMailbox brings mailbox's index up to date with the server, as the
// comment at the top of this file describes, given its {status}.
//
// With retryGaveUp, messages given up on are tried once more.
func syncMailbox(ctx context.Context, client himalayacli.Client, store *fulltext.Store, account, mailbox string, status himalayacli.IMAPStatus, retryGaveUp bool) {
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

	// The list decides what was expunged, what is left to index, and
	// when the mailbox is done, so one shorter than the mailbox (a
	// search the server cut short, an answer himalaya read wrong) stops
	// the run. Messages expunged between the status and the search are
	// told apart by asking the status again.
	if uint64(len(uids)) < status.Messages {
		again, err := client.IMAPStatus(ctx, account, mailbox)
		if err != nil || again.UIDValidity != status.UIDValidity || uint64(len(uids)) < again.Messages {
			holds := status.Messages
			if err == nil {
				holds = again.Messages
			}
			fail(fmt.Errorf("the server listed %d messages of %s, which holds %d; index it again later", len(uids), mailbox, holds))
			return
		}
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
	// failed holds each id to try again with how many runs it failed in;
	// gaveUp those failed in maxTries. Ids no longer on the server drop
	// out of both.
	failed := map[uint64]int{}
	for _, id := range state.Failed {
		if u, err := strconv.ParseUint(id, 10, 64); err == nil && present[u] {
			failed[u] = max(state.Tries[id], 1)
		}
	}
	gaveUp := map[uint64]bool{}
	for _, id := range state.GaveUp {
		u, err := strconv.ParseUint(id, 10, 64)
		switch {
		case err != nil || !present[u]:
		case retryGaveUp:
			// One more try: failing again gives up on it again.
			failed[u] = maxTries - 1
		default:
			gaveUp[u] = true
		}
	}
	// The canaries: the last two messages this sync itself fetched,
	// kept while the server still lists them and they have not failed
	// since. gI (retryGaveUp) picks them anew.
	var canaries []uint64
	for _, u := range []uint64{state.Canary, state.Spare} {
		if u != 0 && present[u] && failed[u] == 0 && !gaveUp[u] && !retryGaveUp {
			canaries = append(canaries, u)
		}
	}
	canaries = append(canaries, 0, 0)
	canary, spare := canaries[0], canaries[1]
	for _, u := range uids {
		switch {
		case gaveUp[u]:
		case failed[u] > 0:
			retry = append(retry, u)
		// Above High; or any at all once the mailbox was done with
		// nothing in it, High still 0.
		case u > state.High && (state.High > 0 || state.Done):
			newer = append(newer, u)
		case !state.Done && (state.Low == 0 || u < state.Low):
			older = append(older, u)
		}
	}
	slices.Reverse(older) // newest first
	st.Total = len(newer) + len(retry) + len(older)
	st.Unreadable = len(failed) + len(gaveUp)
	store.SetStatus(account, mailbox, st)

	r := &syncRun{ctx: ctx, client: client, store: store, account: account, mailbox: mailbox, st: &st, canary: canary, spare: spare}
	save := func() bool {
		state.Canary, state.Spare = r.canary, r.spare
		state.Failed, state.Tries, state.GaveUp = nil, nil, nil
		for _, u := range slices.Sorted(maps.Keys(failed)) {
			id := strconv.FormatUint(u, 10)
			state.Failed = append(state.Failed, id)
			if state.Tries == nil {
				state.Tries = map[string]int{}
			}
			state.Tries[id] = failed[u]
		}
		for _, u := range slices.Sorted(maps.Keys(gaveUp)) {
			state.GaveUp = append(state.GaveUp, strconv.FormatUint(u, 10))
		}
		if err := store.SetSyncState(account, mailbox, state); err != nil {
			fail(err)
			return false
		}
		return true
	}
	// step indexes one chunk, records what failed, and reports whether
	// to go on.
	count := func(u uint64, tries int) {
		if n := tries + 1; n < maxTries {
			failed[u] = n
		} else {
			delete(failed, u)
			gaveUp[u] = true
		}
	}
	step := func(chunk []uint64) error {
		bad, err := r.indexChunk(chunk)
		if errors.Is(err, errUnproven) {
			// Stopped, but what failed so far counts: the rest of
			// the chunk is left as it was.
			for _, u := range bad {
				count(u, failed[u])
			}
			st.Unreadable = len(failed) + len(gaveUp)
			return err
		}
		if err != nil {
			return err
		}
		tries := map[uint64]int{}
		for _, u := range chunk {
			tries[u] = failed[u]
			delete(failed, u)
		}
		for _, u := range bad {
			count(u, tries[u])
		}
		st.Unreadable = len(failed) + len(gaveUp)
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
	// bad is the messages of the chunk at hand that have failed, and
	// good how many of it were read (structure or text).
	bad  []uint64
	good int
	// canary is the last message this sync fetched, in this run or an
	// earlier one, and spare the one before (0: none known): see
	// serverCheck.
	canary, spare uint64
}

// fetchedOK makes u, just fetched, the canary.
func (r *syncRun) fetchedOK(u uint64) {
	if u != r.canary {
		r.canary, r.spare = u, r.canary
	}
}

func (r *syncRun) canGoOn() bool {
	return r.ctx.Err() == nil && r.fetched < runBytes
}

// errServer stops a run when a message's failure is the server's, or
// himalaya's, not the message's: see serverCheck. None of the chunk's
// failures is then counted against its messages.
var errServer = errors.New("the server stopped returning messages")

// errUnproven stops a run whose chunk had maxUnproven failures, nothing
// of it read, and no canary to tell the server from the messages: the
// failures are counted, but the run goes no further.
var errUnproven = errors.New("could not read any message")

// indexChunk indexes the messages of {uids}, returning those that could
// not be (one expunged meanwhile among them, until the next run's list
// drops it). An error is for what stops the run (the server or the index
// out of reach: see serverCheck), not one message; with errUnproven the
// messages returned are those that failed before it stopped. A chunk
// that errs leaves the canaries as they were.
func (r *syncRun) indexChunk(uids []uint64) ([]uint64, error) {
	r.bad, r.good = nil, 0
	canary, spare := r.canary, r.spare
	bad, err := r.indexChunkBad(uids)
	if err != nil {
		r.canary, r.spare = canary, spare
	}
	switch {
	case errors.Is(err, errServer):
		err = fmt.Errorf("%w (in %s); index it again later", err, r.mailbox)
	case errors.Is(err, errUnproven):
		bad = r.bad
		err = fmt.Errorf("%w of %d tried in %s, and none is known readable to tell the server from them; index it again to go on", err, len(bad), r.mailbox)
	}
	return bad, err
}

// failOne records message u of the chunk as failed: the first, and
// every recheckEvery-th after it, first make sure it is the message's
// failure and not the server's (serverCheck); and with no canary and
// nothing of the chunk read, maxUnproven failures stop the run.
func (r *syncRun) failOne(u uint64) error {
	r.bad = append(r.bad, u)
	if len(r.bad)%recheckEvery == 1 {
		if err := r.serverCheck(); err != nil {
			return err
		}
	}
	if r.canary == 0 && r.good == 0 && len(r.bad) >= maxUnproven {
		return errUnproven
	}
	return nil
}

// serverCheck tells whether the server still does what the sync needs,
// erring with errServer if not: it fetches the canary again, structure
// and text, as the sync fetches any message. A canary the server no
// longer lists (expunged meanwhile) gives way to the spare; with none
// the server answering a status is taken for well -- what then fails is
// the messages', counted and in the end given up on, as messages only
// ever broken are.
func (r *syncRun) serverCheck() error {
	for r.canary != 0 {
		gone, err := r.checkCanary()
		if err != nil {
			return err
		}
		if !gone {
			return nil
		}
		r.canary, r.spare = r.spare, 0
	}
	if _, err := r.client.IMAPStatus(r.ctx, r.account, r.mailbox); err != nil {
		return fmt.Errorf("%w: %v", errServer, err)
	}
	return nil
}

// checkCanary fetches the canary again, reporting whether it is gone
// from the mailbox: answered without it, and no longer listed.
func (r *syncRun) checkCanary() (bool, error) {
	metas, err := r.client.IMAPFetchMeta(r.ctx, r.account, r.mailbox, []uint64{r.canary})
	if err != nil {
		return false, fmt.Errorf("%w: %v", errServer, err)
	}
	if len(metas) == 1 {
		docs, bad, err := r.fetchBatchOnce([]messagePlan{planMessage(metas[0])})
		switch {
		case errors.Is(err, errUnreadableAnswer):
			return false, fmt.Errorf("%w: message %d came back unreadable", errServer, r.canary)
		case err != nil:
			return false, fmt.Errorf("%w: %v", errServer, err)
		case len(docs) == 1:
			return false, nil
		case len(bad) > 0:
			return false, fmt.Errorf("%w: message %d is not returned again", errServer, r.canary)
		}
	}
	// Answered without it: gone, or an answer that leaves messages out
	// -- the mailbox's list tells which.
	uids, err := r.client.IMAPUIDs(r.ctx, r.account, r.mailbox)
	if err != nil {
		return false, fmt.Errorf("%w: %v", errServer, err)
	}
	if slices.Contains(uids, r.canary) {
		return false, fmt.Errorf("%w: message %d is listed but not returned", errServer, r.canary)
	}
	return true, nil
}

func (r *syncRun) indexChunkBad(uids []uint64) ([]uint64, error) {
	metas, bad, err := r.fetchMeta(uids)
	if err != nil {
		return nil, err
	}
	// A message the answer left out is tried again, not taken for
	// expunged: one that was is dropped by the next run's list.
	listed := map[uint64]bool{}
	for _, u := range bad {
		listed[u] = true
	}
	plans := make([]messagePlan, 0, len(metas))
	for _, m := range metas {
		listed[m.UID] = true
		plans = append(plans, planMessage(m))
	}
	for _, u := range uids {
		if !listed[u] {
			if err := r.failOne(u); err != nil {
				return nil, err
			}
			bad = append(bad, u)
		}
	}
	var docs []fulltext.Doc
	for _, batch := range batchPlans(plans) {
		got, failed, err := r.fetchBatch(batch)
		if err != nil {
			return nil, err
		}
		docs = append(docs, got...)
		bad = append(bad, failed...)
	}
	if len(bad) > 0 {
		// Checked again at the end of the chunk: a failure late in it
		// may be the server's even when the first was not.
		if err := r.serverCheck(); err != nil {
			return nil, err
		}
	}
	if err := r.store.IndexBatch(r.account, docs); err != nil {
		return nil, err
	}
	r.st.Indexed += len(docs)
	r.store.SetStatus(r.account, r.mailbox, *r.st)
	return bad, nil
}

// fetchMeta fetches the structure of the messages of {uids}. When that
// fails, either some message of them is what the server cannot describe,
// or the server fails: once serverCheck clears the server, fetchMeta
// halves {uids} until it finds the messages, returned as bad -- or
// failOne, checking again as failures add up, finds it is the server.
func (r *syncRun) fetchMeta(uids []uint64) ([]himalayacli.FetchedMessage, []uint64, error) {
	metas, err := r.client.IMAPFetchMeta(r.ctx, r.account, r.mailbox, uids)
	if err == nil || r.ctx.Err() != nil {
		return metas, nil, err
	}
	// The server first, before halving: a failing one would otherwise
	// cost a fetch per message.
	if err := r.serverCheck(); err != nil {
		return nil, nil, err
	}
	return r.bisectMeta(uids)
}

func (r *syncRun) bisectMeta(uids []uint64) ([]himalayacli.FetchedMessage, []uint64, error) {
	if len(uids) == 1 {
		if err := r.failOne(uids[0]); err != nil {
			return nil, nil, err
		}
		return nil, uids, nil
	}
	var metas []himalayacli.FetchedMessage
	var bad []uint64
	for _, half := range [][]uint64{uids[:len(uids)/2], uids[len(uids)/2:]} {
		m, err := r.client.IMAPFetchMeta(r.ctx, r.account, r.mailbox, half)
		if err != nil {
			if r.ctx.Err() != nil {
				return nil, nil, err
			}
			var b []uint64
			if m, b, err = r.bisectMeta(half); err != nil {
				return nil, nil, err
			}
			bad = append(bad, b...)
		} else {
			r.good += len(m)
		}
		metas = append(metas, m...)
	}
	return metas, bad, nil
}

// fetchBatch fetches one batch's header and text parts in one `imap raw`
// session, and turns each message into its index document. An answer it
// cannot read as a whole is fetched again in halves, down to the one
// message it is about.
func (r *syncRun) fetchBatch(batch []messagePlan) ([]fulltext.Doc, []uint64, error) {
	docs, bad, err := r.fetchBatchOnce(batch)
	if len(docs) > 0 {
		r.good += len(docs)
		if u, perr := strconv.ParseUint(docs[len(docs)-1].ID, 10, 64); perr == nil {
			r.fetchedOK(u)
		}
	}
	if err == nil {
		for _, u := range bad {
			if err := r.failOne(u); err != nil {
				return nil, nil, err
			}
		}
	}
	if !errors.Is(err, errUnreadableAnswer) {
		return docs, bad, err
	}
	if len(batch) == 1 {
		if err := r.failOne(batch[0].uid); err != nil {
			return nil, nil, err
		}
		return nil, []uint64{batch[0].uid}, nil
	}
	docs, bad = nil, nil
	for _, half := range [][]messagePlan{batch[:len(batch)/2], batch[len(batch)/2:]} {
		d, b, err := r.fetchBatch(half)
		if err != nil {
			return nil, nil, err
		}
		docs = append(docs, d...)
		bad = append(bad, b...)
	}
	return docs, bad, nil
}

var errUnreadableAnswer = errors.New("unreadable answer")

func (r *syncRun) fetchBatchOnce(batch []messagePlan) ([]fulltext.Doc, []uint64, error) {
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
		return nil, nil, errUnreadableAnswer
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
