package main

import (
	"strings"
	"sync"

	"github.com/Shougo/goda.vim/sdk"
	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// What the full-text index serves besides searching: a message's text,
// shown before its fetch answers (fulltextMessage), and the addresses of
// indexed mail, for completing a recipient (contacts).

// roleCache remembers each account's mailbox roles from every mailbox
// listing the plugin makes (mailboxes, mailboxesAsync, warmInboxes), so
// contacts can tell sent mailboxes without listing them itself.
type roleCache struct {
	mu    sync.Mutex
	roles map[string]map[string]string
}

// newRoleCache returns a cache knowing no account's roles yet.
func newRoleCache() *roleCache {
	return &roleCache{roles: map[string]map[string]string{}}
}

// remember records account's mailboxes' roles, lowercased, replacing what
// was known of it. A nil cache (a plugin built without one, in tests)
// keeps nothing.
func (c *roleCache) remember(account string, mailboxes []himalayacli.Mailbox) {
	if c == nil {
		return
	}
	roles := make(map[string]string, len(mailboxes))
	for _, m := range mailboxes {
		roles[m.Name] = strings.ToLower(m.Role)
	}
	c.mu.Lock()
	c.roles[account] = roles
	c.mu.Unlock()
}

// sent reports whether mailbox of account holds sent mail: its role says
// so, or, its role unknown, its name does ("Sent", "Sent Messages",
// "[Gmail]/Sent Mail").
func (c *roleCache) sent(account, mailbox string) bool {
	var role string
	known := false
	if c != nil {
		c.mu.Lock()
		role, known = c.roles[account][mailbox]
		c.mu.Unlock()
	}
	if known && role != "" {
		return role == "sent"
	}
	name := strings.ToLower(mailbox)
	if i := strings.LastIndexAny(name, "/."); i >= 0 {
		name = name[i+1:]
	}
	return strings.HasPrefix(name, "sent")
}

// indexedMessage is a message as the index holds it, shaped like
// Readable so the Vim side draws it the same way.
type indexedMessage struct {
	Readable
	// BodySkipped says the index has no body for it (it was too large to
	// fetch, say): Body is empty for that reason, not because it is.
	BodySkipped bool `json:"bodySkipped"`
}

// fulltextMessage is message id of account's mailbox as the index holds
// it, nil (JSON null) when it does not: what a preview shows while the
// message itself is being fetched.
func (p plugin) fulltextMessage(account, mailbox, id string) (any, error) {
	d, ok, err := p.fulltext.Get(account, mailbox, id)
	if err != nil || !ok {
		return nil, err
	}
	return sdk.Generic(indexedMessage{
		Readable: Readable{
			From:        d.From,
			To:          d.To,
			Cc:          d.Cc,
			Subject:     d.Subject,
			Date:        d.Date,
			Body:        d.Body,
			Attachments: d.Attachments,
		},
		BodySkipped: d.BodySkipped,
	})
}

// contactsResult is what contacts answers.
type contactsResult struct {
	Contacts []contactItem `json:"contacts"`
	// Complete is false while some account's addresses are still being
	// read from its index: asking again later may find more.
	Complete bool `json:"complete"`
}

// contactItem is one address offered for a recipient field.
type contactItem struct {
	Address string `json:"address"`
	Name    string `json:"name"`
	// Word is what goes into the field: "Name <address>", the name quoted
	// when it needs to be, or the bare address when there is no name.
	Word   string `json:"word"`
	SentTo int    `json:"sentTo"`
	Seen   int    `json:"seen"`
}

// contacts is at most {limit} addresses of indexed mail matching {query}
// (in the address or the name, case ignored), best first: those written
// to before the others (see fulltext.Store.Contacts).
func (p plugin) contacts(query string, limit int) (any, error) {
	found, complete := p.fulltext.Contacts(query, limit, p.roles.sent)
	out := contactsResult{Contacts: make([]contactItem, 0, len(found)), Complete: complete}
	for _, c := range found {
		out.Contacts = append(out.Contacts, contactItem{
			Address: c.Address,
			Name:    c.Name,
			Word:    formatAddress(c.Name, c.Address),
			SentTo:  c.SentTo,
			Seen:    c.Seen,
		})
	}
	return sdk.Generic(out)
}

// formatAddress is name and address as a header's address: the bare
// address without a name, the name in double quotes when it holds
// anything RFC 5322 would read as more than a name.
func formatAddress(name, address string) string {
	name = strings.TrimSpace(name)
	if name == "" || strings.EqualFold(name, address) {
		return address
	}
	if strings.ContainsAny(name, `()<>[]:;@\,."`) {
		name = `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(name) + `"`
	}
	return name + " <" + address + ">"
}
