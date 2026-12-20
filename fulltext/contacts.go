package fulltext

import (
	"math"
	"net/mail"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/blevesearch/bleve/v2"
)

// Contact is one address the indexed mail names in From, To or Cc, as
// Store.Contacts ranks it for completing a recipient.
type Contact struct {
	Address string `json:"address"`
	// Name is the display name it was last given, "" for none.
	Name string `json:"name"`
	// SentTo is how many times it is in To or Cc of a message in a sent
	// mailbox: mail one wrote to it.
	SentTo int `json:"sentTo"`
	// Seen is how many times it is named anywhere else.
	Seen int `json:"seen"`
	// Last is the date of the latest message naming it, zero when none
	// had a date.
	Last time.Time `json:"last"`
}

// tally is what the index says of one address of one account: how many
// times each mailbox names it, in From and in To or Cc, kept by mailbox
// so that which mailboxes are sent ones can be decided when asked.
type tally struct {
	name   string
	nameAt time.Time
	from   map[string]int
	toCc   map[string]int
	last   time.Time
}

// addressBook is one account's tallies, by lowercased address.
type addressBook struct {
	// ready is whether the whole index has been read in; until then,
	// tallies hold what was read so far.
	ready   bool
	tallies map[string]*tally
	// noted are the documents (by docID) IndexBatch counted while the
	// book was being read in: the build passes over them when it meets
	// them in the index, so as not to count them twice. Dropped once
	// ready.
	noted map[string]struct{}
}

// contacts holds the address books, by account. Built from the index in
// the background (Store.WarmContacts), then kept up to date by every
// IndexBatch: the index has no field to ask for "every address" directly.
type contacts struct {
	mu    sync.Mutex
	books map[string]*addressBook
}

// contactsPage is how many messages a build reads from the index at once.
const contactsPage = 1000

// WarmContacts starts reading every indexed account's addresses in the
// background, for Contacts to answer from. An account read already, or
// being read, is left alone.
func (s *Store) WarmContacts() {
	accounts, err := s.Accounts()
	if err != nil {
		return
	}
	for _, account := range accounts {
		if b := s.startBook(account); b != nil {
			go s.buildBook(account, b)
		}
	}
}

// startBook makes an empty book for account unless it has one, and
// returns the one it made for the caller to build, nil when it made
// none.
func (s *Store) startBook(account string) *addressBook {
	s.contacts.mu.Lock()
	defer s.contacts.mu.Unlock()
	if s.contacts.books == nil {
		s.contacts.books = map[string]*addressBook{}
	}
	if _, ok := s.contacts.books[account]; ok {
		return nil
	}
	b := &addressBook{tallies: map[string]*tally{}, noted: map[string]struct{}{}}
	s.contacts.books[account] = b
	return b
}

// buildBook reads every message of account's index into b, the book
// startBook made for it, a page at a time, holding the index only while
// it reads one. Should a page fail, the book is dropped, for the next
// WarmContacts to try again. It stops as soon as b is no longer
// account's book (dropContacts): what it read is another base
// directory's mail, and the book there now has a build of its own.
func (s *Store) buildBook(account string, b *addressBook) {
	var after []string
	for {
		docs, next, err := s.addressPage(account, after)
		if err != nil {
			s.contacts.mu.Lock()
			if s.contacts.books[account] == b {
				delete(s.contacts.books, account)
			}
			s.contacts.mu.Unlock()
			return
		}
		if !s.notePage(account, b, docs) {
			return
		}
		if next == nil {
			break
		}
		after = next
	}
	s.contacts.mu.Lock()
	b.ready, b.noted = true, nil
	s.contacts.mu.Unlock()
}

// addressPage reads the address fields of the page of account's messages
// after {after} (nil: the first page), in document id order, and the
// cursor for the next page, nil after the last.
func (s *Store) addressPage(account string, after []string) ([]Doc, []string, error) {
	idx, release, err := s.acquire(account, false)
	if err != nil {
		return nil, nil, err
	}
	defer release()
	req := bleve.NewSearchRequestOptions(bleve.NewMatchAllQuery(), contactsPage, 0, false)
	req.Fields = []string{fieldMailbox, fieldFrom, fieldTo, fieldCc, fieldDate}
	req.SortBy([]string{"_id"})
	req.SearchAfter = after
	res, err := idx.Search(req)
	if err != nil {
		return nil, nil, err
	}
	docs := make([]Doc, 0, len(res.Hits))
	for _, hit := range res.Hits {
		mailbox := fieldString(hit.Fields[fieldMailbox])
		docs = append(docs, Doc{
			Mailbox: mailbox,
			// The reverse of docID.
			ID:   strings.TrimPrefix(hit.ID, mailbox+"/"),
			From: fieldString(hit.Fields[fieldFrom]),
			To:   fieldString(hit.Fields[fieldTo]),
			Cc:   fieldString(hit.Fields[fieldCc]),
			Date: fieldString(hit.Fields[fieldDate]),
		})
	}
	if len(res.Hits) < contactsPage {
		return docs, nil, nil
	}
	return docs, []string{res.Hits[len(res.Hits)-1].ID}, nil
}

// noteContacts counts the addresses of docs, just indexed, into
// account's book, if it has one. A message indexed again (read again,
// say) is counted again: the counts rank, they need not be exact.
func (s *Store) noteContacts(account string, docs []Doc) {
	s.contacts.mu.Lock()
	defer s.contacts.mu.Unlock()
	b := s.contacts.books[account]
	if b == nil {
		return
	}
	for _, d := range docs {
		if !b.ready {
			b.noted[docID(d.Mailbox, d.ID)] = struct{}{}
		}
		b.count(d)
	}
}

// notePage counts the addresses of docs, a page buildBook read from
// account's index, into b, less the documents IndexBatch counted
// already (addressBook.noted). It reports whether b is still account's
// book, counting nothing when it is not.
func (s *Store) notePage(account string, b *addressBook, docs []Doc) bool {
	s.contacts.mu.Lock()
	defer s.contacts.mu.Unlock()
	if s.contacts.books[account] != b {
		return false
	}
	for _, d := range docs {
		if _, ok := b.noted[docID(d.Mailbox, d.ID)]; !ok {
			b.count(d)
		}
	}
	return true
}

// count adds the addresses of d's From, To and Cc to b's tallies. The
// name kept for an address is the one the latest message gave it; one
// that only repeats the address is no name.
func (b *addressBook) count(d Doc) {
	at := parseDate(d.Date)
	for _, field := range []struct {
		text string
		from bool
	}{{d.From, true}, {d.To, false}, {d.Cc, false}} {
		for _, a := range parseAddresses(field.text) {
			key := strings.ToLower(a.Address)
			t := b.tallies[key]
			if t == nil {
				t = &tally{from: map[string]int{}, toCc: map[string]int{}}
				b.tallies[key] = t
			}
			if field.from {
				t.from[d.Mailbox]++
			} else {
				t.toCc[d.Mailbox]++
			}
			if at.After(t.last) {
				t.last = at
			}
			if a.Name != "" && !strings.EqualFold(a.Name, a.Address) &&
				(t.name == "" || !at.Before(t.nameAt)) {
				t.name, t.nameAt = a.Name, at
			}
		}
	}
}

// addressText is what an address may be made of, where no parser says.
const addressText = `[^\s<>,;:"()\[\]]+@[^\s<>,;:"()\[\]]+`

// bareAddress finds what looks like an address in text no parser takes.
var bareAddress = regexp.MustCompile(addressText)

// angleAddress takes "name <address>" apart where the name is one no
// parser takes: a decoded name left with an "@", a colon or a bracket
// in it, unquoted.
var angleAddress = regexp.MustCompile(`^([^<>]*)<\s*(` + addressText + `)\s*>$`)

// parseAddresses reads a From, To or Cc header, as decoded text: an
// address list when it parses as one, else, of each address of it, what
// parses as one, or the address in angle brackets and the name before
// it, or whatever looks like an address, with no name.
func parseAddresses(text string) []*mail.Address {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil
	}
	if list, err := mail.ParseAddressList(text); err == nil {
		return list
	}
	var out []*mail.Address
	for _, part := range splitAddresses(text) {
		part = strings.TrimSpace(part)
		if a, err := mail.ParseAddress(part); err == nil {
			out = append(out, a)
			continue
		}
		if m := angleAddress.FindStringSubmatch(part); m != nil {
			out = append(out, &mail.Address{Name: strings.Trim(m[1], "\"' \t"), Address: m[2]})
			continue
		}
		for _, addr := range bareAddress.FindAllString(part, -1) {
			// Quoted in passing ('a@example.com'), or ending a sentence.
			if addr = strings.Trim(addr, "'."); strings.Contains(addr, "@") {
				out = append(out, &mail.Address{Address: addr})
			}
		}
	}
	return out
}

// splitAddresses splits an address list at its commas, less those
// inside a quoted name; at every comma when the quotes do not pair up.
func splitAddresses(text string) []string {
	if strings.Count(text, `"`)%2 != 0 {
		return strings.Split(text, ",")
	}
	var out []string
	quoted := false
	start := 0
	for i := 0; i < len(text); i++ {
		switch text[i] {
		case '"':
			quoted = !quoted
		case ',':
			if !quoted {
				out = append(out, text[start:i])
				start = i + 1
			}
		}
	}
	return append(out, text[start:])
}

// Contacts returns at most limit addresses of every indexed account's
// mail whose address or name contains query (case ignored; every one
// for ""), best first, and whether the books are complete: false while
// some are still being read in (WarmContacts, which this starts for any
// account not read yet).
//
// sent tells which mailboxes are sent ones. An address in their To or Cc
// is one written to, and ranks above every address that only wrote, or
// was copied; an address in their From is one's own, and is left out.
// Within each of the two, the more often and the more recently named,
// the higher.
func (s *Store) Contacts(query string, limit int, sent func(account, mailbox string) bool) ([]Contact, bool) {
	s.WarmContacts()
	now := s.now()
	query = strings.ToLower(strings.TrimSpace(query))

	s.contacts.mu.Lock()
	merged := map[string]*Contact{}
	nameAt := map[string]time.Time{}
	own := map[string]bool{}
	complete := true
	for account, b := range s.contacts.books {
		complete = complete && b.ready
		for key, t := range b.tallies {
			c := merged[key]
			if c == nil {
				c = &Contact{Address: key}
				merged[key] = c
			}
			for mailbox, n := range t.from {
				if sent(account, mailbox) {
					own[key] = true
				} else {
					c.Seen += n
				}
			}
			for mailbox, n := range t.toCc {
				if sent(account, mailbox) {
					c.SentTo += n
				} else {
					c.Seen += n
				}
			}
			if t.last.After(c.Last) {
				c.Last = t.last
			}
			if t.name != "" && (c.Name == "" || t.nameAt.After(nameAt[key])) {
				c.Name, nameAt[key] = t.name, t.nameAt
			}
		}
	}
	s.contacts.mu.Unlock()

	out := make([]Contact, 0, len(merged))
	for key, c := range merged {
		if own[key] {
			continue
		}
		if query != "" && !strings.Contains(key, query) &&
			!strings.Contains(strings.ToLower(c.Name), query) {
			continue
		}
		out = append(out, *c)
	}
	score := func(c Contact) float64 {
		age := 0.0
		if !c.Last.IsZero() {
			age = math.Max(0, now.Sub(c.Last).Hours()/24)
		}
		return float64(3*c.SentTo+c.Seen) / (1 + age/180)
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if (a.SentTo > 0) != (b.SentTo > 0) {
			return a.SentTo > 0
		}
		if sa, sb := score(a), score(b); sa != sb {
			return sa > sb
		}
		return a.Address < b.Address
	})
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out, complete
}

// dropContacts forgets every address book: for a new base directory,
// whose indexes are other ones.
func (s *Store) dropContacts() {
	s.contacts.mu.Lock()
	s.contacts.books = nil
	s.contacts.mu.Unlock()
}
