package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/fulltext"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// The test binary doubles as a fake himalaya for syncMailbox: run with
// fakeIMAPEnv set to a directory, it answers `imap status/search/fetch/
// raw` from that directory's fakeMailbox (state.json) and logs every raw
// command it is sent (raw.log).
const fakeIMAPEnv = "GODA_HIMALAYA_FAKE_IMAP"

func TestMain(m *testing.M) {
	if dir := os.Getenv(fakeIMAPEnv); dir != "" {
		os.Exit(fakeIMAP(dir, os.Args[1:]))
	}
	os.Exit(m.Run())
}

type fakePart struct {
	Section    string `json:"section"`
	MIMEHeader string `json:"mimeHeader"`
	Body       string `json:"body"`
}

type fakeMessage struct {
	Header    string               `json:"header"`
	Parts     []fakePart           `json:"parts"`
	Structure himalayacli.BodyPart `json:"structure"`
	// FailRaw makes a raw FETCH of the message answer NO.
	FailRaw bool `json:"failRaw"`
}

type fakeMailbox struct {
	UIDValidity uint64                 `json:"uidValidity"`
	Messages    map[uint64]fakeMessage `json:"messages"`
	// PoisonMeta makes a structure fetch that includes one of them fail
	// as a whole; OmitMeta leaves them out of its answer; Unlisted leaves
	// them out of `imap search`.
	PoisonMeta []uint64 `json:"poisonMeta"`
	OmitMeta   []uint64 `json:"omitMeta"`
	Unlisted   []uint64 `json:"unlisted"`
	// FailStatus makes `imap status` fail.
	FailStatus bool `json:"failStatus"`
	// BrokenRaw makes a raw FETCH of the message answer with a literal
	// cut short, leaving the whole answer unreadable.
	BrokenRaw []uint64 `json:"brokenRaw"`
	// DieAfterFetches makes every command fail once that many structure
	// fetches were made (0: never).
	DieAfterFetches int `json:"dieAfterFetches"`
	// StaleStatusOnce is added to the message count of the first
	// `imap status` answer only: messages expunged meanwhile.
	StaleStatusOnce int `json:"staleStatusOnce"`
	// NoIMAP declares the account's backend maildir, answering `message
	// read` instead.
	NoIMAP bool `json:"noIMAP"`
	// Vanishing are expunged right after the first `imap search`: listed
	// by it, then neither returned nor listed again.
	Vanishing []uint64 `json:"vanishing"`
}

func fakeIMAP(dir string, args []string) int {
	var mb fakeMailbox
	b, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err != nil {
		fmt.Println(`{"error":"no state"}`)
		return 1
	}
	json.Unmarshal(b, &mb)
	uids := make([]uint64, 0, len(mb.Messages))
	for u := range mb.Messages {
		uids = append(uids, u)
	}
	slices.Sort(uids)
	if len(args) >= 2 && args[0] == "imap" {
		n, _ := os.ReadFile(filepath.Join(dir, "fetches"))
		count, _ := strconv.Atoi(string(n))
		if args[1] == "fetch" {
			os.WriteFile(filepath.Join(dir, "fetches"), []byte(strconv.Itoa(count+1)), 0o644)
		}
		if mb.DieAfterFetches > 0 && count >= mb.DieAfterFetches {
			fmt.Println(`{"error":"connection reset"}`)
			return 1
		}
	}
	out := json.NewEncoder(os.Stdout)
	if len(args) >= 2 && args[0] == "account" && args[1] == "list" {
		backends := []string{"imap", "smtp"}
		if mb.NoIMAP {
			backends = []string{"maildir"}
		}
		out.Encode(map[string]any{"accounts": []map[string]any{{"name": "acct", "backends": backends}}})
		return 0
	}
	if len(args) >= 3 && args[0] == "message" && args[1] == "read" {
		log, _ := os.OpenFile(filepath.Join(dir, "raw.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
		fmt.Fprintln(log, "read", args[2])
		log.Close()
		u, _ := strconv.ParseUint(args[2], 10, 64)
		m, ok := mb.Messages[u]
		if !mb.NoIMAP || !ok {
			fmt.Println(`{"error":"no such message"}`)
			return 1
		}
		body := ""
		if len(m.Parts) > 0 {
			body = m.Parts[0].Body
		}
		out.Encode(map[string]string{"message": m.Header + body})
		return 0
	}
	if len(args) < 2 || args[0] != "imap" {
		fmt.Println(`{"error":"not imap"}`)
		return 1
	}
	switch args[1] {
	case "status":
		if mb.FailStatus {
			fmt.Println(`{"error":"connection refused"}`)
			return 1
		}
		messages := uint64(len(uids))
		if mb.StaleStatusOnce > 0 {
			if _, err := os.Stat(filepath.Join(dir, "statused")); err != nil {
				os.WriteFile(filepath.Join(dir, "statused"), nil, 0o644)
				messages += uint64(mb.StaleStatusOnce)
			}
		}
		next := uint64(1)
		if len(uids) > 0 {
			next = uids[len(uids)-1] + 1
		}
		out.Encode(map[string]uint64{"messages": messages, "uid_next": next, "uid_validity": mb.UIDValidity})
	case "search":
		ids := []map[string]uint64{}
		_, err := os.Stat(filepath.Join(dir, "searched"))
		searchedBefore := err == nil
		os.WriteFile(filepath.Join(dir, "searched"), nil, 0o644)
		for _, u := range uids {
			if searchedBefore && slices.Contains(mb.Vanishing, u) {
				continue
			}
			if !slices.Contains(mb.Unlisted, u) {
				ids = append(ids, map[string]uint64{"id": u})
			}
		}
		out.Encode(map[string]any{"uid_mode": true, "ids": ids})
	case "fetch":
		want := parseSet(args[len(args)-1])
		var msgs []himalayacli.FetchedMessage
		for _, u := range uids {
			if want(u) && slices.Contains(mb.PoisonMeta, u) {
				fmt.Println(`{"error":"cannot represent a structure"}`)
				return 1
			}
		}
		for _, u := range uids {
			if !want(u) || slices.Contains(mb.OmitMeta, u) || slices.Contains(mb.Vanishing, u) {
				continue
			}
			m := mb.Messages[u]
			st := m.Structure
			msgs = append(msgs, himalayacli.FetchedMessage{UID: u, Structure: &st, Envelope: &himalayacli.FetchedEnvelope{}})
		}
		out.Encode(map[string]any{"messages": msgs})
	case "raw":
		log, _ := os.OpenFile(filepath.Join(dir, "raw.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
		defer log.Close()
		fetchRe := regexp.MustCompile(`^(\S+) UID FETCH (\d+) \((.*)\)$`)
		itemRe := regexp.MustCompile(`BODY\.PEEK\[([^\]]*)\](<[^>]*>)?`)
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			line := strings.TrimRight(sc.Text(), "\r")
			fmt.Fprintln(log, line)
			tag, _, _ := strings.Cut(line, " ")
			mm := fetchRe.FindStringSubmatch(line)
			if mm == nil {
				fmt.Printf("%s OK done\r\n", tag)
				continue
			}
			u, _ := strconv.ParseUint(mm[2], 10, 64)
			m, ok := mb.Messages[u]
			if !ok {
				fmt.Printf("%s OK nothing\r\n", tag)
				continue
			}
			if m.FailRaw {
				fmt.Printf("%s NO failed\r\n", tag)
				continue
			}
			if slices.Contains(mb.BrokenRaw, u) {
				fmt.Printf("* 1 FETCH (UID %d BODY[HEADER] {99999}\r\ncut short", u)
				return 0
			}
			fmt.Printf("* 1 FETCH (UID %d", u)
			for _, it := range itemRe.FindAllStringSubmatch(mm[3], -1) {
				sec := it[1]
				var v string
				switch {
				case sec == "HEADER":
					v = m.Header
				case strings.HasSuffix(sec, ".MIME"):
					for _, p := range m.Parts {
						if p.Section+".MIME" == sec {
							v = p.MIMEHeader
						}
					}
				default:
					for _, p := range m.Parts {
						if p.Section == sec {
							v = p.Body
						}
					}
				}
				origin := ""
				if it[2] != "" {
					origin = "<0>"
				}
				fmt.Printf(" BODY[%s]%s {%d}\r\n%s", sec, origin, len(v), v)
			}
			fmt.Printf(")\r\n%s OK done\r\n", tag)
		}
	default:
		fmt.Println(`{"error":"unknown"}`)
		return 1
	}
	return 0
}

// parseSet reads an IMAP sequence set into a membership test.
func parseSet(set string) func(uint64) bool {
	type span struct{ lo, hi uint64 }
	var spans []span
	for _, part := range strings.Split(set, ",") {
		lo, hi, isRange := strings.Cut(part, ":")
		a, _ := strconv.ParseUint(lo, 10, 64)
		b := a
		if isRange {
			b, _ = strconv.ParseUint(hi, 10, 64)
		}
		spans = append(spans, span{a, b})
	}
	return func(u uint64) bool {
		for _, s := range spans {
			if u >= s.lo && u <= s.hi {
				return true
			}
		}
		return false
	}
}

type fakeIMAPServer struct {
	t      *testing.T
	dir    string
	client himalayacli.Client
	mb     fakeMailbox
	// retry is runSync's retryGaveUp.
	retry bool
}

func newFakeIMAPServer(t *testing.T) *fakeIMAPServer {
	t.Helper()
	dir := t.TempDir()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(dir, "himalaya")
	body := "#!/bin/sh\n" + fakeIMAPEnv + "='" + dir + "' exec '" + exe + "' \"$@\"\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return &fakeIMAPServer{t: t, dir: dir, client: himalayacli.Client{Bin: script},
		mb: fakeMailbox{UIDValidity: 1, Messages: map[uint64]fakeMessage{}}}
}

func (f *fakeIMAPServer) save() {
	b, _ := json.Marshal(f.mb)
	if err := os.WriteFile(filepath.Join(f.dir, "state.json"), b, 0o644); err != nil {
		f.t.Fatal(err)
	}
	os.Remove(filepath.Join(f.dir, "raw.log"))
	os.Remove(filepath.Join(f.dir, "fetches"))
	os.Remove(filepath.Join(f.dir, "statused"))
	os.Remove(filepath.Join(f.dir, "searched"))
}

// fetches is how many structure fetches were tried since the last save,
// failed ones included.
func (f *fakeIMAPServer) fetches() int {
	b, _ := os.ReadFile(filepath.Join(f.dir, "fetches"))
	n, _ := strconv.Atoi(string(b))
	return n
}

func (f *fakeIMAPServer) rawLog() string {
	b, _ := os.ReadFile(filepath.Join(f.dir, "raw.log"))
	return string(b)
}

func strp(s string) *string { return &s }
func u64p(n uint64) *uint64 { return &n }
func b64(s string) string   { return base64.StdEncoding.EncodeToString([]byte(s)) }
func leaf(ct string, size int) himalayacli.BodyPart {
	return himalayacli.BodyPart{ContentType: ct, Size: u64p(uint64(size))}
}

func header(subject string) string {
	return "From: =?UTF-8?B?" + b64("山田 太郎") + "?= <yamada@example.com>\r\nTo: me@example.com\r\nSubject: " +
		subject + "\r\nMessage-ID: <" + subject + "@x>\r\nDate: Fri, 18 Dec 2026 12:00:00 +0900\r\n" +
		"MIME-Version: 1.0\r\n\r\n"
}

// withAttachment is multipart/mixed: a base64 Japanese text/plain part,
// and a PDF the sync must never fetch.
func withAttachment(subject, text string) fakeMessage {
	pdf := himalayacli.BodyPart{ContentType: "application/pdf", Name: strp("slides_v2.pdf"), Size: u64p(5 << 20)}
	return fakeMessage{
		Header: header(subject),
		Parts: []fakePart{{Section: "1",
			MIMEHeader: "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n",
			Body:       b64(text)}},
		Structure: himalayacli.BodyPart{ContentType: "multipart/mixed",
			Parts: []himalayacli.BodyPart{leaf("text/plain", len(b64(text))), pdf}},
	}
}

func singlePart(subject, text string) fakeMessage {
	m := fakeMessage{Header: header(subject)}
	m.Header = strings.TrimSuffix(m.Header, "\r\n") + "Content-Type: text/plain; charset=UTF-8\r\n\r\n"
	m.Parts = []fakePart{{Section: "1", Body: text}}
	m.Structure = leaf("text/plain", len(text))
	return m
}

// htmlStub is multipart/alternative with a stub text/plain part and the
// real content in text/html.
func htmlStub(subject string) fakeMessage {
	return fakeMessage{
		Header: header(subject),
		Parts: []fakePart{
			{Section: "1", MIMEHeader: "Content-Type: text/plain; charset=UTF-8\r\n\r\n", Body: "View in browser"},
			{Section: "2", MIMEHeader: "Content-Type: text/html; charset=UTF-8\r\n\r\n", Body: "<p>格子QCDセミナー</p>"},
		},
		Structure: himalayacli.BodyPart{ContentType: "multipart/alternative",
			Parts: []himalayacli.BodyPart{leaf("text/plain", 15), leaf("text/html", 40)}},
	}
}

func newSyncStore(t *testing.T) *fulltext.Store {
	t.Helper()
	s := fulltext.NewStore()
	s.SetBaseDir(t.TempDir())
	t.Cleanup(func() { s.Close() })
	return s
}

func runSync(t *testing.T, f *fakeIMAPServer, s *fulltext.Store) fulltext.Status {
	t.Helper()
	f.save()
	if !s.TryStart("acct", "INBOX") {
		t.Fatal("TryStart")
	}
	indexMailbox(context.Background(), f.client, s, "acct", "INBOX", f.retry)
	return s.GetStatus("acct", "INBOX")
}

func hits(t *testing.T, s *fulltext.Store, query string) []string {
	t.Helper()
	res, err := s.MatchBodyInMailbox("acct", "INBOX", query, 50)
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, r := range res {
		ids = append(ids, r.ID)
	}
	slices.Sort(ids)
	return ids
}

func TestSyncMailboxFetchesTextOnly(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[10] = withAttachment("a", "研究会の資料を添付します")
	f.mb.Messages[20] = singlePart("b", "plain single part")
	f.mb.Messages[30] = htmlStub("c")
	s := newSyncStore(t)

	st := runSync(t, f, s)
	if st.Error != "" || st.Indexed != 3 || st.Total != 3 || st.Running {
		t.Fatalf("status %+v", st)
	}
	log := f.rawLog()
	if !strings.Contains(log, `x0 EXAMINE "INBOX"`) {
		t.Errorf("the mailbox was not opened read-only:\n%s", log)
	}
	if strings.Contains(log, "BODY[") {
		t.Errorf("a fetch that would mark a message seen:\n%s", log)
	}
	for _, line := range strings.Split(log, "\n") {
		if strings.Contains(line, "UID FETCH 10 ") && strings.Contains(line, "[2") {
			t.Errorf("the attachment was fetched: %s", line)
		}
	}
	for q, want := range map[string]string{"資料": "10", "slides": "10", "single": "20", "格子QCD": "30", "yamada": "10 20 30", "太郎": "10 20 30"} {
		if got := strings.Join(hits(t, s, q), " "); got != want {
			t.Errorf("query %q: got %q, want %q", q, got, want)
		}
	}
	state, ok, err := s.SyncState("acct", "INBOX")
	if err != nil || !ok || !state.Done || state.High != 30 || state.Low != 10 || state.UIDValidity != 1 {
		t.Errorf("state %+v (ok %v, err %v)", state, ok, err)
	}

	// Again, with new mail and one message expunged: only the new one is
	// fetched, and the expunged one leaves the index.
	f.mb.Messages[40] = singlePart("d", "brand new")
	delete(f.mb.Messages, 20)
	st = runSync(t, f, s)
	if st.Error != "" || st.Indexed != 1 || st.Total != 1 {
		t.Errorf("second run status %+v", st)
	}
	if log := f.rawLog(); strings.Count(log, "UID FETCH") != 1 || !strings.Contains(log, "UID FETCH 40 ") {
		t.Errorf("second run fetched:\n%s", log)
	}
	if got := hits(t, s, "single"); len(got) != 0 {
		t.Errorf("the expunged message is still found: %v", got)
	}
	if got := hits(t, s, "brand"); strings.Join(got, " ") != "40" {
		t.Errorf("the new message: %v", got)
	}

	// Nothing new: no fetch at all.
	st = runSync(t, f, s)
	if st.Error != "" || st.Total != 0 || f.rawLog() != "" {
		t.Errorf("an up-to-date run: status %+v, raw log %q", st, f.rawLog())
	}
}

func TestSyncMailboxRetriesFailures(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "first")
	bad := singlePart("b", "second")
	bad.FailRaw = true
	f.mb.Messages[2] = bad
	s := newSyncStore(t)

	st := runSync(t, f, s)
	if st.Error != "" || st.Indexed != 1 {
		t.Fatalf("status %+v", st)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if !state.Done || strings.Join(state.Failed, ",") != "2" {
		t.Fatalf("state %+v, want done with 2 failed", state)
	}

	bad.FailRaw = false
	f.mb.Messages[2] = bad
	st = runSync(t, f, s)
	if st.Error != "" || st.Indexed != 1 {
		t.Errorf("retry status %+v", st)
	}
	state, _, _ = s.SyncState("acct", "INBOX")
	if len(state.Failed) != 0 {
		t.Errorf("still failed: %v", state.Failed)
	}
	if got := hits(t, s, "second"); strings.Join(got, " ") != "2" {
		t.Errorf("the retried message: %v", got)
	}
}

func TestSyncMailboxRebuildsOnUIDValidityChange(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "apple")
	s := newSyncStore(t)
	runSync(t, f, s)

	f.mb.UIDValidity = 2
	f.mb.Messages = map[uint64]fakeMessage{1: singlePart("b", "banana")}
	st := runSync(t, f, s)
	if st.Error != "" || st.Indexed != 1 {
		t.Fatalf("status %+v", st)
	}
	if got := hits(t, s, "apple"); len(got) != 0 {
		t.Errorf("a message from before the renumbering survived: %v", got)
	}
	if got := hits(t, s, "banana"); strings.Join(got, " ") != "1" {
		t.Errorf("the renumbered message: %v", got)
	}
}

func TestPlanMessage(t *testing.T) {
	m := himalayacli.FetchedMessage{UID: 5, Structure: &himalayacli.BodyPart{ContentType: "multipart/mixed",
		Parts: []himalayacli.BodyPart{
			{ContentType: "multipart/alternative", Parts: []himalayacli.BodyPart{leaf("text/plain", 5000), leaf("text/html", 9000)}},
			{ContentType: "image/png", Name: strp("figure.png"), Size: u64p(100)},
			{ContentType: "message/rfc822", Size: u64p(100)},
		}}}
	pm := planMessage(m)
	if len(pm.parts) != 1 || pm.parts[0].section != "1.1" || pm.parts[0].html || pm.single {
		t.Errorf("parts %+v single %v", pm.parts, pm.single)
	}
	if strings.Join(pm.attachments, ",") != "figure.png" {
		t.Errorf("attachments %v", pm.attachments)
	}
	if got := pm.fetchItems(); got != "BODY.PEEK[HEADER] BODY.PEEK[1.1.MIME] BODY.PEEK[1.1]<0.262144>" {
		t.Errorf("items %q", got)
	}
}

// A mailbox synced while empty must still index the mail that arrives
// in it later.
func TestSyncMailboxIndexesMailArrivingInAnEmptyMailbox(t *testing.T) {
	f := newFakeIMAPServer(t)
	s := newSyncStore(t)
	if st := runSync(t, f, s); st.Error != "" || st.Total != 0 {
		t.Fatalf("empty: %+v", st)
	}
	f.mb.Messages[1] = singlePart("a", "first arrival")
	f.mb.Messages[2] = singlePart("b", "second arrival")
	if st := runSync(t, f, s); st.Error != "" || st.Indexed != 2 {
		t.Fatalf("after mail arrived: %+v", st)
	}
	if got := strings.Join(hits(t, s, "arrival"), " "); got != "1 2" {
		t.Errorf("hits %q", got)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if state.High != 2 || !state.Done {
		t.Errorf("state %+v", state)
	}
}

// A message whose structure the server cannot give, or leaves out, is
// tried again in later runs and then given up on, never blocking the
// rest of its chunk, and never taken for expunged.
func TestSyncMailboxSkipsWhatItCannotDescribe(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 6; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "ordinary text")
	}
	f.mb.PoisonMeta = []uint64{2}
	f.mb.OmitMeta = []uint64{5}
	s := newSyncStore(t)

	st := runSync(t, f, s)
	if st.Error != "" || st.Indexed != 4 || st.Unreadable != 2 {
		t.Fatalf("status %+v", st)
	}
	if got := strings.Join(hits(t, s, "ordinary"), " "); got != "1 3 4 6" {
		t.Errorf("hits %q", got)
	}
	for run := 2; run <= maxTries; run++ {
		if st := runSync(t, f, s); st.Error != "" || st.Total != 2 || st.Unreadable != 2 {
			t.Fatalf("run %d: %+v", run, st)
		}
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed) != 0 || strings.Join(state.GaveUp, " ") != "2 5" {
		t.Errorf("after %d runs: %+v", maxTries, state)
	}
	if st := runSync(t, f, s); st.Total != 0 || st.Unreadable != 2 {
		t.Errorf("given up on, still fetched: %+v", st)
	}

	// Readable again, but given up on: stays so. Expunged: forgotten.
	delete(f.mb.Messages, 2)
	f.mb.PoisonMeta = nil
	runSync(t, f, s)
	state, _, _ = s.SyncState("acct", "INBOX")
	if strings.Join(state.GaveUp, " ") != "5" {
		t.Errorf("an expunged message is still counted: %+v", state)
	}
}

// A UID list shorter than the mailbox stops the run, changing nothing:
// not the index, not the ids to try again, not how far it got.
func TestSyncMailboxDistrustsAShortList(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 4; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "kept text")
	}
	f.mb.Messages[3] = fakeMessage{Header: header("m3"), FailRaw: true,
		Parts: []fakePart{{Section: "1", Body: "kept text"}}, Structure: leaf("text/plain", 9)}
	s := newSyncStore(t)
	runSync(t, f, s)
	before, _, _ := s.SyncState("acct", "INBOX")
	if strings.Join(before.Failed, " ") != "3" {
		t.Fatalf("setup: %+v", before)
	}

	for _, unlisted := range [][]uint64{{1}, {3}, {1, 2, 3, 4}} {
		f.mb.Unlisted = unlisted
		if st := runSync(t, f, s); !strings.Contains(st.Error, "listed") {
			t.Errorf("unlisted %v: want an error, got %+v", unlisted, st)
		}
		if got := strings.Join(hits(t, s, "kept"), " "); got != "1 2 4" {
			t.Errorf("unlisted %v: hits %q", unlisted, got)
		}
		after, _, _ := s.SyncState("acct", "INBOX")
		if !reflect.DeepEqual(after, before) {
			t.Errorf("unlisted %v: state %+v, was %+v", unlisted, after, before)
		}
	}
}

// A fresh mailbox listed short is not marked done with what it left out.
func TestSyncMailboxDoesNotFinishOnAShortList(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 4; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	f.mb.Unlisted = []uint64{1, 3}
	s := newSyncStore(t)
	runSync(t, f, s)
	f.mb.Unlisted = nil
	if st := runSync(t, f, s); st.Indexed != 4 {
		t.Errorf("status %+v", st)
	}
}

// When every structure fetch fails, the message the sync fetched last
// failing with them, the run stops with an error, counting no try.
func TestSyncMailboxStopsWhenEverythingFails(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	s := newSyncStore(t)
	runSync(t, f, s)
	f.mb.PoisonMeta = []uint64{1}
	for u := uint64(2); u <= 41; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
		f.mb.PoisonMeta = append(f.mb.PoisonMeta, u)
	}
	for run := 1; run <= maxTries+1; run++ {
		if st := runSync(t, f, s); !strings.Contains(st.Error, "stopped returning") || st.Unreadable != 0 {
			t.Fatalf("run %d: %+v", run, st)
		}
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed)+len(state.GaveUp) != 0 {
		t.Errorf("state %+v", state)
	}
	f.mb.PoisonMeta = nil
	if st := runSync(t, f, s); st.Indexed != 40 {
		t.Errorf("once the server is well: %+v", st)
	}
}

// A mailbox the sync never fetched anything of has nothing to check the
// server against but its status: while that answers, what fails is
// counted, and given up on -- one only ever broken never sticks -- and
// gI brings it back once readable.
func TestSyncMailboxCountsFailuresWithNothingFetchedYet(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	f.mb.PoisonMeta = []uint64{1}
	s := newSyncStore(t)
	for run := 1; run <= maxTries; run++ {
		if st := runSync(t, f, s); st.Error != "" || st.Unreadable != 1 {
			t.Fatalf("run %d: %+v", run, st)
		}
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if !state.Done || strings.Join(state.GaveUp, " ") != "1" {
		t.Errorf("state %+v", state)
	}
	f.mb.PoisonMeta = nil
	f.retry = true
	if st := runSync(t, f, s); st.Indexed != 1 {
		t.Errorf("retried once readable: %+v", st)
	}
}

// A new mailbox whose first chunk has many broken messages among good
// ones indexes the good ones and counts the broken.
func TestSyncMailboxFirstChunkWithManyBroken(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 200; u++ {
		m := singlePart(fmt.Sprint("m", u), "text")
		m.FailRaw = u%20 == 0
		f.mb.Messages[u] = m
	}
	s := newSyncStore(t)
	if st := runSync(t, f, s); st.Error != "" || st.Indexed != 190 || st.Unreadable != 10 {
		t.Errorf("status %+v", st)
	}
}

// A message indexed because it was read (indexQueue), not by the sync,
// is never taken as one the server can return: here its structure
// cannot be fetched, and mail arriving after it is still indexed.
func TestSyncMailboxCanaryIsOnlyWhatTheSyncFetched(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 5; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	s := newSyncStore(t)
	runSync(t, f, s)
	f.mb.Messages[6] = singlePart("m6", "text")
	f.mb.PoisonMeta = []uint64{6}
	if err := s.Index(fulltext.Doc{Account: "acct", Mailbox: "INBOX", ID: "6", Body: "read before the sync"}); err != nil {
		t.Fatal(err)
	}
	f.mb.Messages[7] = singlePart("m7", "text")
	if st := runSync(t, f, s); st.Error != "" || st.Indexed != 1 || st.Unreadable != 1 {
		t.Errorf("status %+v", st)
	}
}

// The canary expunged meanwhile is not the server failing.
func TestSyncMailboxCanaryGoneIsNotTheServer(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 3; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	s := newSyncStore(t)
	runSync(t, f, s)
	// Gone between the run's list and the check.
	f.mb.Vanishing = []uint64{3}
	// Failing before anything else of the run succeeds: checked
	// against the canary from the last run.
	m := singlePart("m4", "text")
	m.FailRaw = true
	f.mb.Messages[4] = m
	if st := runSync(t, f, s); st.Error != "" || st.Unreadable != 1 {
		t.Errorf("status %+v", st)
	}
}

// The check at the end of a chunk catches a server that failed after the
// first check passed.
func TestSyncMailboxChecksTheServerAtTheEndOfAChunk(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	s := newSyncStore(t)
	runSync(t, f, s)
	m := singlePart("b", "text")
	m.FailRaw = true
	f.mb.Messages[2] = m
	f.mb.Messages[3] = singlePart("c", "text")
	// Fetch 1: the chunk; 2: the first failure's check; 3: the end's,
	// whose text fetch then finds the server gone.
	f.mb.DieAfterFetches = 3
	if st := runSync(t, f, s); st.Error == "" || st.Unreadable != 0 {
		t.Errorf("status %+v", st)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	// Message 3 was fetched in the chunk that failed: the canary stays
	// the one from before it.
	if len(state.Failed) != 0 || state.Canary != 1 {
		t.Errorf("state %+v", state)
	}
}

// The server dying in the middle of finding a poison message stops the
// run, counting no try.
func TestSyncMailboxStopsWhenTheServerDiesMidSearch(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 64; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	f.mb.PoisonMeta = []uint64{17}
	f.mb.DieAfterFetches = 3
	s := newSyncStore(t)
	if st := runSync(t, f, s); st.Error == "" || st.Unreadable != 0 {
		t.Errorf("status %+v", st)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed)+len(state.GaveUp) != 0 {
		t.Errorf("state %+v", state)
	}
}

// An answer that cannot be read costs only the message it is about,
// not the rest of its batch.
func TestSyncMailboxIsolatesAnUnreadableAnswer(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 20; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	f.mb.BrokenRaw = []uint64{7}
	s := newSyncStore(t)
	if st := runSync(t, f, s); st.Error != "" || st.Indexed != 19 || st.Unreadable != 1 {
		t.Errorf("status %+v", st)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if strings.Join(state.Failed, " ") != "7" {
		t.Errorf("state %+v", state)
	}
}

// gI tries the messages given up on once more.
func TestSyncMailboxRetriesGivenUpOnRequest(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	f.mb.Messages[2] = singlePart("b", "text")
	f.mb.OmitMeta = []uint64{2}
	s := newSyncStore(t)
	for range maxTries {
		runSync(t, f, s)
	}
	f.mb.OmitMeta = nil
	if st := runSync(t, f, s); st.Total != 0 || st.Unreadable != 1 {
		t.Fatalf("given up on, without retry: %+v", st)
	}
	f.retry = true
	if st := runSync(t, f, s); st.Indexed != 1 || st.Unreadable != 0 {
		t.Errorf("with retry: %+v", st)
	}
	if got := strings.Join(hits(t, s, "text"), " "); got != "1 2" {
		t.Errorf("hits %q", got)
	}
}

// An IMAP account whose server does not answer reports the error, and
// never falls back to reading whole messages.
func TestSyncMailboxDoesNotFallBackOnAnError(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	f.mb.FailStatus = true
	s := newSyncStore(t)
	st := runSync(t, f, s)
	if !strings.Contains(st.Error, "connection refused") || st.Indexed != 0 {
		t.Errorf("status %+v", st)
	}
}

// Messages that each fail on their own, a few per chunk, keep being
// counted and given up on even once they add up to more than any one
// chunk would hold: they never stop the run.
func TestSyncMailboxGivesUpOnManyScatteredFailures(t *testing.T) {
	f := newFakeIMAPServer(t)
	var broken []string
	for u := uint64(1); u <= 450; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
		if u%37 == 0 {
			m := f.mb.Messages[u]
			m.FailRaw = true
			f.mb.Messages[u] = m
			broken = append(broken, fmt.Sprint(u))
		}
	}
	s := newSyncStore(t)
	for run := 1; run <= maxTries; run++ {
		if st := runSync(t, f, s); st.Error != "" || st.Unreadable != len(broken) {
			t.Fatalf("run %d: %+v", run, st)
		}
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed) != 0 || strings.Join(state.GaveUp, " ") != strings.Join(broken, " ") || !state.Done {
		t.Errorf("state %+v", state)
	}
}

// A handful of new messages that all fail while the server fails too
// (the canary, a message indexed before, fails with them) stop the run
// without a try counted against them.
func TestSyncMailboxBlamesTheServerForAFewNewMessages(t *testing.T) {
	for _, mode := range []string{"structure", "answer"} {
		t.Run(mode, func(t *testing.T) {
			f := newFakeIMAPServer(t)
			for u := uint64(1); u <= 5; u++ {
				f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
			}
			s := newSyncStore(t)
			runSync(t, f, s)
			for u := uint64(6); u <= 8; u++ {
				f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
			}
			for u := uint64(1); u <= 8; u++ {
				if mode == "structure" {
					f.mb.PoisonMeta = append(f.mb.PoisonMeta, u)
				} else {
					f.mb.BrokenRaw = append(f.mb.BrokenRaw, u)
				}
			}
			for run := 1; run <= maxTries; run++ {
				if st := runSync(t, f, s); !strings.Contains(st.Error, "stopped returning") || st.Unreadable != 0 {
					t.Fatalf("run %d: %+v", run, st)
				}
			}
			f.mb.PoisonMeta, f.mb.BrokenRaw = nil, nil
			if st := runSync(t, f, s); st.Indexed != 3 {
				t.Errorf("once the server is well: %+v", st)
			}
		})
	}
}

// A list shorter than the first status only because messages were
// expunged meanwhile (a second status agrees with it) goes on.
func TestSyncMailboxAcceptsAListShortenedByExpunges(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	f.mb.Messages[2] = singlePart("b", "text")
	f.mb.StaleStatusOnce = 1
	s := newSyncStore(t)
	if st := runSync(t, f, s); st.Error != "" || st.Indexed != 2 {
		t.Errorf("status %+v", st)
	}
}

// A message given up on and retried with gI is given up on again after
// that one try if it fails again.
func TestSyncMailboxGivesUpAgainAfterARetry(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	f.mb.Messages[2] = singlePart("b", "text")
	f.mb.OmitMeta = []uint64{2}
	s := newSyncStore(t)
	for range maxTries {
		runSync(t, f, s)
	}
	f.retry = true
	runSync(t, f, s)
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed) != 0 || strings.Join(state.GaveUp, " ") != "2" {
		t.Errorf("state %+v", state)
	}
}

// After a move, the message leaves {from}'s entries; on IMAP {to}'s sync
// picks it up (no read by the old id), elsewhere it is read again and
// indexed in {to}.
func TestReindexMoved(t *testing.T) {
	for _, imap := range []bool{true, false} {
		t.Run(fmt.Sprint("imap=", imap), func(t *testing.T) {
			f := newFakeIMAPServer(t)
			f.mb.NoIMAP = !imap
			f.mb.Messages[1] = singlePart("a", "moved text")
			f.save()
			s := newSyncStore(t)
			if err := s.Index(fulltext.Doc{Account: "acct", Mailbox: "INBOX", ID: "1", Body: "moved text"}); err != nil {
				t.Fatal(err)
			}
			reindexMoved(context.Background(), f.client, s, "acct", "INBOX", "Archive", []string{"1"})
			if got := hits(t, s, "moved"); len(got) != 0 {
				t.Errorf("still in INBOX: %v", got)
			}
			res, err := s.MatchBodyInMailbox("acct", "Archive", "moved", 10)
			if err != nil {
				t.Fatal(err)
			}
			if imap && (len(res) != 0 || strings.Contains(f.rawLog(), "read")) {
				t.Errorf("IMAP: read by the old id, or indexed: %v\n%s", res, f.rawLog())
			}
			if !imap && len(res) != 1 {
				t.Errorf("not indexed in Archive: %v", res)
			}
		})
	}
}

// Telling the server's failure from the messages' stops at once, not
// after halving the whole chunk down to every message: checked before
// the halving, against the canary from an earlier run, or with none
// against the status.
func TestSyncMailboxBlamesTheServerEarly(t *testing.T) {
	for _, synced := range []bool{true, false} {
		t.Run(fmt.Sprint("synced=", synced), func(t *testing.T) {
			f := newFakeIMAPServer(t)
			s := newSyncStore(t)
			if synced {
				f.mb.Messages[1] = singlePart("a", "text")
				runSync(t, f, s)
			}
			for u := uint64(2); u <= 121; u++ {
				f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
				f.mb.PoisonMeta = append(f.mb.PoisonMeta, u)
			}
			if synced {
				f.mb.PoisonMeta = append(f.mb.PoisonMeta, 1)
			} else {
				// Nothing to check against but the status: the
				// server gone altogether.
				f.mb.DieAfterFetches = 1
			}
			if st := runSync(t, f, s); !strings.Contains(st.Error, "stopped returning") {
				t.Fatalf("status %+v", st)
			}
			if n := f.fetches(); n > 3 {
				t.Errorf("%d structure fetches before giving the server the blame", n)
			}
		})
	}
}

// A server dying while a poison message is being looked for is caught
// within a few failures, not after halving the whole chunk.
func TestSyncMailboxNoticesTheServerDyingMidSearch(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	s := newSyncStore(t)
	runSync(t, f, s)
	for u := uint64(2); u <= 201; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	// The leftmost message is the poison, so the halving reaches it
	// first: the chunk, the check before halving, 7 halvings, the leaf's
	// check and one more -- and then the server dies, failing the rest.
	f.mb.PoisonMeta = []uint64{2}
	f.mb.DieAfterFetches = 11
	if st := runSync(t, f, s); st.Error == "" || st.Unreadable != 0 {
		t.Fatalf("status %+v", st)
	}
	if n := f.fetches(); n > 40 {
		t.Errorf("%d structure fetches", n)
	}
}

// The canaries are the last two messages the sync fetched; a run picks
// the spare when the canary is gone, and drops one that has failed
// since; gI picks them anew.
func TestSyncMailboxKeepsTwoCanaries(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 5; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
	}
	s := newSyncStore(t)
	runSync(t, f, s)
	f.mb.Messages[6] = singlePart("m6", "text")
	runSync(t, f, s)
	state, _, _ := s.SyncState("acct", "INBOX")
	if state.Canary != 6 || state.Spare != 5 {
		t.Fatalf("state %+v", state)
	}

	// 6 archived during the run: the spare takes over, and the server
	// failing on it as on everything is blamed, not the new messages.
	f.mb.Vanishing = []uint64{6}
	f.mb.PoisonMeta = []uint64{5}
	for u := uint64(7); u <= 10; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
		f.mb.PoisonMeta = append(f.mb.PoisonMeta, u)
	}
	if st := runSync(t, f, s); !strings.Contains(st.Error, "stopped returning") || st.Unreadable != 0 {
		t.Errorf("status %+v", st)
	}
	// The chunk erred: the canaries are left as they were, 6 to be
	// dropped by the next run's list.
	state, _, _ = s.SyncState("acct", "INBOX")
	if state.Canary != 6 || state.Spare != 5 {
		t.Errorf("state %+v", state)
	}

	// gI: picked anew -- none, until something is fetched.
	delete(f.mb.Messages, 6)
	f.mb.Vanishing = nil
	f.mb.PoisonMeta = nil
	f.retry = true
	runSync(t, f, s)
	state, _, _ = s.SyncState("acct", "INBOX")
	if state.Canary != 10 || state.Spare != 0 {
		t.Errorf("after gI: %+v", state)
	}
}

// A canary the answer leaves out while the mailbox still lists it is the
// server's (or himalaya's) failure, not a message gone.
func TestSyncMailboxCanaryListedButNotReturned(t *testing.T) {
	f := newFakeIMAPServer(t)
	f.mb.Messages[1] = singlePart("a", "text")
	s := newSyncStore(t)
	runSync(t, f, s)
	f.mb.OmitMeta = []uint64{1}
	m := singlePart("b", "text")
	m.FailRaw = true
	f.mb.Messages[2] = m
	if st := runSync(t, f, s); !strings.Contains(st.Error, "listed but not returned") || st.Unreadable != 0 {
		t.Errorf("status %+v", st)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if state.Canary != 1 || len(state.Failed) != 0 {
		t.Errorf("state %+v", state)
	}
}

// With no canary and nothing of a chunk read, a run stops after a few
// failures, counting them, instead of halving the whole mailbox.
func TestSyncMailboxBoundsWhatItTriesWithNothingToCheckAgainst(t *testing.T) {
	f := newFakeIMAPServer(t)
	for u := uint64(1); u <= 450; u++ {
		f.mb.Messages[u] = singlePart(fmt.Sprint("m", u), "text")
		f.mb.PoisonMeta = append(f.mb.PoisonMeta, u)
	}
	s := newSyncStore(t)
	st := runSync(t, f, s)
	if !strings.Contains(st.Error, "could not read any") || st.Unreadable != maxUnproven {
		t.Errorf("status %+v", st)
	}
	if n := f.fetches(); n > 3*maxUnproven {
		t.Errorf("%d structure fetches", n)
	}
	state, _, _ := s.SyncState("acct", "INBOX")
	if len(state.Failed) != maxUnproven || state.Done || state.Low != 0 {
		t.Errorf("state %+v", state)
	}
}
