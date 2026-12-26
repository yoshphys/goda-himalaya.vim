// Package himalayacli wraps the himalaya CLI (github.com/pimalaya/himalaya)
// and its JSON output. It is the only place in this plugin that knows a CLI
// flag name or a JSON field name: when the CLI's command surface changes
// again, only this package should need to change.
//
// Two sets of types live here, on purpose:
//
//   - the unexported *Wire types mirror the CLI's own JSON output, and are
//     the only ones decoded from it;
//   - the exported types are this plugin's own shape, whose json tags are
//     what the Vim side sees (sdk.Generic encodes them as is).
//
// So a renamed or restructured field in the CLI's output is fixed in a
// *Wire type and its conversion, without the Vim side ever noticing.
package himalayacli

// Account is one account declared in himalaya's config.
type Account struct {
	Name     string   `json:"name"`
	Default  bool     `json:"default"`
	Backends []string `json:"backends"`
}

type accountWire struct {
	Name     string   `json:"name"`
	Default  bool     `json:"default"`
	Backends []string `json:"backends"`
}

type accountListWire struct {
	Accounts []accountWire `json:"accounts"`
}

// Mailbox is one mailbox of an account. Total/Unread are nil when the
// backend does not report them.
type Mailbox struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Role   string `json:"role"`
	Total  *int   `json:"total"`
	Unread *int   `json:"unread"`
}

type mailboxWire struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Role   string `json:"role"`
	Total  *int   `json:"total"`
	Unread *int   `json:"unread"`
}

type mailboxListWire struct {
	Mailboxes []mailboxWire `json:"mailboxes"`
}

// Address is one entry of an envelope's From/To.
type Address struct {
	Name  string `json:"name"`
	Email string `json:"email"`
}

type addressWire struct {
	Name  string `json:"name"`
	Email string `json:"email"`
}

type flagWire struct {
	Raw  string `json:"raw"`
	Iana string `json:"iana"`
}

// Envelope is one message's headers, as listed by Envelopes/Search.
type Envelope struct {
	ID      string    `json:"id"`
	Subject string    `json:"subject"`
	From    []Address `json:"from"`
	To      []Address `json:"to"`
	// Sender is the first From address's display name, or its email when
	// it has none ("" when there is no From at all): the one string a list
	// line or a fuzzy matcher shows for "who sent this".
	Sender string `json:"sender"`
	Date   string `json:"date"`
	// Flags are lower-case flag names: the IANA name ("seen", "flagged",
	// "answered", "draft", "deleted") where there is one, else the raw
	// keyword as the backend reports it.
	Flags []string `json:"flags"`
}

// envelopeWire mirrors one entry of `envelope list/search --json`'s
// "envelopes". Only the fields this plugin uses are kept; the CLI emits
// more (message-id, in-reply-to, size, has-attachment).
type envelopeWire struct {
	ID      string        `json:"id"`
	Subject string        `json:"subject"`
	From    []addressWire `json:"from"`
	To      []addressWire `json:"to"`
	Date    string        `json:"date"`
	Flags   []flagWire    `json:"flags"`
}

type envelopeListWire struct {
	Envelopes []envelopeWire `json:"envelopes"`
}

func (w envelopeWire) envelope() Envelope {
	e := Envelope{
		ID:      w.ID,
		Subject: w.Subject,
		From:    addresses(w.From),
		To:      addresses(w.To),
		Date:    w.Date,
		Flags:   make([]string, 0, len(w.Flags)),
	}
	if len(w.From) > 0 {
		e.Sender = w.From[0].Name
		if e.Sender == "" {
			e.Sender = w.From[0].Email
		}
	}
	for _, f := range w.Flags {
		if f.Iana != "" {
			e.Flags = append(e.Flags, f.Iana)
		} else if f.Raw != "" {
			e.Flags = append(e.Flags, f.Raw)
		}
	}
	return e
}

func addresses(ws []addressWire) []Address {
	out := make([]Address, len(ws))
	for i, w := range ws {
		out[i] = Address(w)
	}
	return out
}

func envelopes(ws []envelopeWire) []Envelope {
	out := make([]Envelope, len(ws))
	for i, w := range ws {
		out[i] = w.envelope()
	}
	return out
}

// DraftFields is a draft to compose, reply to, or forward a message, as
// the CLI prefills it. Addresses are plain RFC 5322-formatted strings
// ("Name <email>" or bare "email").
type DraftFields struct {
	From    string   `json:"from"`
	To      []string `json:"to"`
	Cc      []string `json:"cc"`
	Bcc     []string `json:"bcc"`
	Subject string   `json:"subject"`
	Body    string   `json:"body"`
}

// draftFieldsWire mirrors the "decoded fields" JSON that `message
// compose/reply/forward --json` emit when given neither `--save` nor
// `--send`: unlike envelopeWire's from/to, addresses here are strings, as
// the CLI itself renders them, not {name, email} objects.
type draftFieldsWire struct {
	From    string   `json:"from"`
	To      []string `json:"to"`
	Cc      []string `json:"cc"`
	Bcc     []string `json:"bcc"`
	Subject string   `json:"subject"`
	Body    string   `json:"body"`
}

// DraftSend is what SendDraft/SaveDraft need to compose, reply to, or
// forward a message (sending it or just saving it to Drafts,
// respectively): the user-edited fields, plus (for Mode "reply"/
// "forward") the source message both re-fetch for threading headers.
type DraftSend struct {
	Account       string   `json:"account"`
	Mode          string   `json:"mode"`          // "compose", "reply" or "forward"
	SourceID      string   `json:"sourceId"`      // reply/forward only
	SourceMailbox string   `json:"sourceMailbox"` // reply/forward only
	To            []string `json:"to"`
	Cc            []string `json:"cc"`
	Bcc           []string `json:"bcc"`
	Subject       string   `json:"subject"`
	// Attach is the paths of the files to attach, absolute (the Vim
	// side resolves them against its own working directory).
	Attach []string `json:"attach"`
	// Body is the whole body as sent, already carrying any quoted source
	// text (as ReplyDraft/ForwardDraft prefilled it): SendDraft never
	// quotes the source again.
	Body string `json:"body"`
	// Save overrides the mailbox a copy is appended to ("" leaves
	// himalaya's own message.send.save-copy config in charge).
	Save string `json:"save"`
}
