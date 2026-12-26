package himalayacli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"

	"github.com/yoshphys/goda-himalaya.vim/mailmime"
)

// Client runs the himalaya CLI. The zero value runs the "himalaya" binary
// found on PATH with no extra config path.
type Client struct {
	// Bin is the himalaya executable. Defaults to "himalaya".
	Bin string
	// ConfigPath overrides himalaya's -c/--config flag when non-empty.
	ConfigPath string
}

func (c *Client) bin() string {
	if c.Bin != "" {
		return c.Bin
	}
	return "himalaya"
}

func (c *Client) run(ctx context.Context, args []string, out any) error {
	full := args
	if c.ConfigPath != "" {
		full = append([]string{"-c", c.ConfigPath}, full...)
	}
	cmd := exec.CommandContext(ctx, c.bin(), full...)
	stdout, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			// With --json, the CLI reports its errors as JSON on stdout
			// rather than on stderr: show whichever one has something.
			detail := strings.TrimSpace(string(exitErr.Stderr))
			if detail == "" {
				detail = strings.TrimSpace(string(stdout))
			}
			return fmt.Errorf("himalaya %v: %w: %s", args, err, detail)
		}
		return fmt.Errorf("himalaya %v: %w", args, err)
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(stdout, out); err != nil {
		return fmt.Errorf("himalaya %v: decoding JSON: %w", args, err)
	}
	return nil
}

// Accounts runs `himalaya account list --json`.
func (c *Client) Accounts(ctx context.Context) ([]Account, error) {
	var res accountListWire
	if err := c.run(ctx, []string{"account", "list", "--json"}, &res); err != nil {
		return nil, err
	}
	out := make([]Account, len(res.Accounts))
	for i, a := range res.Accounts {
		out[i] = Account(a)
	}
	return out, nil
}

// Mailboxes runs `himalaya mailbox list --account <account> --json`.
func (c *Client) Mailboxes(ctx context.Context, account string) ([]Mailbox, error) {
	var res mailboxListWire
	args := []string{"mailbox", "list", "--json"}
	if account != "" {
		args = append(args, "--account="+account)
	}
	if err := c.run(ctx, args, &res); err != nil {
		return nil, err
	}
	out := make([]Mailbox, len(res.Mailboxes))
	for i, m := range res.Mailboxes {
		out[i] = Mailbox(m)
	}
	return out, nil
}

// account/mailbox are joined into their own flag (--account=foo, not
// --account foo): himalaya's own CLI parser (clap) treats a value
// starting with "-" as the start of another flag rather than this
// one's value, which a mailbox name (IMAP-server-originated, not
// chosen by this plugin) could plausibly be -- confirmed against the
// real CLI (`--mailbox -Odd` fails with "unexpected argument", while
// `--mailbox=-Odd` does not).
func accountMailboxArgs(account, mailbox string) []string {
	var args []string
	if account != "" {
		args = append(args, "--account="+account)
	}
	if mailbox != "" {
		args = append(args, "--mailbox="+mailbox)
	}
	return args
}

// Envelopes runs `himalaya envelope list --account <a> --mailbox <m>
// --page-size <pageSize> --page <page> --json`. page starts at 1; pageSize
// <= 0 leaves it to himalaya's own configured default.
func (c *Client) Envelopes(ctx context.Context, account, mailbox string, page, pageSize int) ([]Envelope, error) {
	var res envelopeListWire
	args := []string{"envelope", "list", "--json"}
	args = append(args, accountMailboxArgs(account, mailbox)...)
	if page > 0 {
		args = append(args, "--page", fmt.Sprint(page))
	}
	if pageSize > 0 {
		args = append(args, "--page-size", fmt.Sprint(pageSize))
	}
	if err := c.run(ctx, args, &res); err != nil {
		return nil, err
	}
	out := envelopes(res.Envelopes)
	c.fillMissingDates(ctx, account, mailbox, out)
	return out, nil
}

// Search runs `himalaya envelope search --account <a> --mailbox <m>
// --page <page> --page-size <pageSize> --json <query>`, query being the
// shared query language (e.g. "subject foo and not flag seen"). page
// starts at 1, same convention as Envelopes; <= 0 leaves it to
// himalaya's own default (page 1).
func (c *Client) Search(ctx context.Context, account, mailbox, query string, page, pageSize int) ([]Envelope, error) {
	var res envelopeListWire
	args := []string{"envelope", "search", "--json"}
	args = append(args, accountMailboxArgs(account, mailbox)...)
	if page > 0 {
		args = append(args, "--page", fmt.Sprint(page))
	}
	if pageSize > 0 {
		args = append(args, "--page-size", fmt.Sprint(pageSize))
	}
	if query != "" {
		args = append(args, query)
	}
	if err := c.run(ctx, args, &res); err != nil {
		return nil, err
	}
	out := envelopes(res.Envelopes)
	c.fillMissingDates(ctx, account, mailbox, out)
	return out, nil
}

// fillMissingDates backfills envelopes whose Date himalaya itself
// reported empty (envelope list/search's own "date" can be null, e.g. a
// message with no Date header at all, sent by some broken or
// script-driven client) from their raw bytes' topmost Received header
// (mailmime.FallbackDate), best effort: one that still yields nothing is
// left empty rather than failing the whole list.
func (c *Client) fillMissingDates(ctx context.Context, account, mailbox string, envelopes []Envelope) {
	for i := range envelopes {
		if envelopes[i].Date != "" {
			continue
		}
		raw, err := c.Read(ctx, account, mailbox, envelopes[i].ID, false)
		if err != nil {
			continue
		}
		envelopes[i].Date = mailmime.FallbackDate(raw)
	}
}

type rawMessageWire struct {
	Message string `json:"message"`
}

// Read runs `himalaya message read <id> --account <a> --mailbox <m> --raw
// [--seen]` and returns the raw RFC 5322 bytes.
func (c *Client) Read(ctx context.Context, account, mailbox, id string, markSeen bool) (string, error) {
	var res rawMessageWire
	args := []string{"message", "read", id, "--raw", "--json"}
	args = append(args, accountMailboxArgs(account, mailbox)...)
	if markSeen {
		args = append(args, "--seen")
	}
	if err := c.run(ctx, args, &res); err != nil {
		return "", err
	}
	return res.Message, nil
}

type attachmentDownloadWire struct {
	// Attachments' own per-entry shape is left unparsed: this only ever
	// needs the count (confirmed against the real CLI: `{"attachments":
	// []}` when there are none), never any field of an individual entry.
	Attachments []json.RawMessage `json:"attachments"`
}

// DownloadAttachments runs `himalaya attachment download <id>
// [attachmentID...] --account <a> --mailbox <m> [--dir <dir>] --json`,
// saving message {id}'s attachments to disk (all of them when
// {attachmentIDs} is empty; dir empty leaves it to himalaya's own
// configured downloads-dir). Returns how many were saved. A name
// colliding with an existing file in the destination is suffixed by
// himalaya itself rather than overwritten.
func (c *Client) DownloadAttachments(ctx context.Context, account, mailbox, id string, attachmentIDs []string, dir string) (int, error) {
	var res attachmentDownloadWire
	args := []string{"attachment", "download", id}
	args = append(args, attachmentIDs...)
	args = append(args, accountMailboxArgs(account, mailbox)...)
	if dir != "" {
		args = append(args, "--dir="+dir)
	}
	args = append(args, "--json")
	if err := c.run(ctx, args, &res); err != nil {
		return 0, err
	}
	return len(res.Attachments), nil
}

// ComposeDraft runs `himalaya message compose --body "" --json` to get a
// blank draft (the "decoded fields" response the CLI gives when --json is
// set and neither --save nor --send is), prefilled with the account's
// From address.
func (c *Client) ComposeDraft(ctx context.Context, account string) (DraftFields, error) {
	args := []string{"message", "compose", "--body", "", "--json"}
	if account != "" {
		args = append(args, "--account="+account)
	}
	return c.draft(ctx, args)
}

// ReplyDraft runs `himalaya message reply <id> --body "" --json`: the
// decoded fields of a reply to message id, body already carrying the
// quoted source (posting-style "top", himalaya's default).
func (c *Client) ReplyDraft(ctx context.Context, account, mailbox, id string) (DraftFields, error) {
	args := []string{"message", "reply", id, "--body", "", "--json"}
	return c.draft(ctx, append(args, accountMailboxArgs(account, mailbox)...))
}

// ForwardDraft is ReplyDraft's forward equivalent.
func (c *Client) ForwardDraft(ctx context.Context, account, mailbox, id string) (DraftFields, error) {
	args := []string{"message", "forward", id, "--body", "", "--json"}
	return c.draft(ctx, append(args, accountMailboxArgs(account, mailbox)...))
}

func (c *Client) draft(ctx context.Context, args []string) (DraftFields, error) {
	var res draftFieldsWire
	if err := c.run(ctx, args, &res); err != nil {
		return DraftFields{}, err
	}
	return DraftFields(res), nil
}

// draftArgs builds the `message compose/reply/forward` invocation
// SendDraft/SaveDraft both start from, up to (not including) whichever
// --save/--send flag(s) distinguish the two. {verb} ("sending"/"saving")
// only flavors an error message. The body goes through a temp file (not
// --body) since it may be arbitrarily long; the returned cleanup func
// removes it and must be called (via defer) by the caller regardless of
// the returned error -- a temp file may already exist even when this
// itself fails (e.g. on the write), and a nil cleanup is never returned.
// For "reply"/"forward", d.SourceID/d.SourceMailbox pick the source
// message again for its In-Reply-To/References, with `--posting-style
// none` so the CLI does not quote the source a second time (d.Body
// already carries the quote ReplyDraft/ForwardDraft prefilled, as the
// user edited it); d.To/Cc/Bcc/Subject override the CLI's own derived
// ones; each of d.Attach is attached.
func draftArgs(d DraftSend, verb string) (args []string, cleanup func(), err error) {
	cleanup = func() {}
	switch d.Mode {
	case "reply", "forward":
		if d.SourceID == "" {
			return nil, cleanup, fmt.Errorf("%s a %s: no source message id", verb, d.Mode)
		}
		args = []string{"message", d.Mode, d.SourceID, "--posting-style", "none"}
		args = append(args, accountMailboxArgs(d.Account, d.SourceMailbox)...)
	case "compose", "":
		args = []string{"message", "compose"}
		if d.Account != "" {
			args = append(args, "--account="+d.Account)
		}
	default:
		return nil, cleanup, fmt.Errorf("%s a draft: unknown mode %q (want compose, reply or forward)", verb, d.Mode)
	}

	tmp, err := os.CreateTemp("", "himalaya-body-*")
	if err != nil {
		return nil, cleanup, fmt.Errorf("creating the body temp file: %w", err)
	}
	cleanup = func() { os.Remove(tmp.Name()) }
	if _, err := tmp.WriteString(d.Body); err != nil {
		tmp.Close()
		return nil, cleanup, fmt.Errorf("writing the body temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return nil, cleanup, fmt.Errorf("writing the body temp file: %w", err)
	}

	// Each joined into its own flag (--to=foo, not --to foo): see
	// accountMailboxArgs' own doc comment for why -- an address or
	// subject a user actually typed could start with "-" just as
	// plausibly as a mailbox name could.
	for _, to := range d.To {
		args = append(args, "--to="+to)
	}
	for _, cc := range d.Cc {
		args = append(args, "--cc="+cc)
	}
	for _, bcc := range d.Bcc {
		args = append(args, "--bcc="+bcc)
	}
	if d.Subject != "" {
		args = append(args, "--subject="+d.Subject)
	}
	for _, path := range d.Attach {
		args = append(args, "--attach="+path)
	}
	args = append(args, "--body-file", tmp.Name())
	return args, cleanup, nil
}

// SendDraft sends d: draftArgs() plus --save (if d.Save names an
// override) and --send.
func (c *Client) SendDraft(ctx context.Context, d DraftSend) error {
	args, cleanup, err := draftArgs(d, "sending")
	defer cleanup()
	if err != nil {
		return err
	}
	if d.Save != "" {
		args = append(args, "--save="+d.Save)
	}
	args = append(args, "--send")
	return c.run(ctx, args, nil)
}

// SaveDraft saves d to the account's own Drafts mailbox WITHOUT sending
// it: draftArgs() plus --save drafts, no --send. "drafts" is a role
// name, resolved by himalaya itself the same way `--mailbox drafts`
// would be (see `himalaya message reply --help`'s own --mailbox doc:
// "mailbox roles the backend knows (inbox, sent, drafts, trash...)"),
// not a literal mailbox name this needs to know in advance. d.Save is
// never consulted here -- that field is specifically about where a copy
// of a message actually SENT goes, orthogonal to a plain save.
func (c *Client) SaveDraft(ctx context.Context, d DraftSend) error {
	args, cleanup, err := draftArgs(d, "saving")
	defer cleanup()
	if err != nil {
		return err
	}
	args = append(args, "--save", "drafts")
	return c.run(ctx, args, nil)
}

// Flag runs `himalaya flag add/remove --account <a> --mailbox <m> --flag
// <f>... <ids>...`.
func (c *Client) Flag(ctx context.Context, account, mailbox string, add bool, flags, ids []string) error {
	op := "remove"
	if add {
		op = "add"
	}
	args := []string{"flag", op}
	args = append(args, accountMailboxArgs(account, mailbox)...)
	for _, f := range flags {
		args = append(args, "--flag="+f)
	}
	args = append(args, ids...)
	return c.run(ctx, args, nil)
}

// Move runs `himalaya message move --account <a> --from <from> --to <to>
// <ids>...`.
func (c *Client) Move(ctx context.Context, account, from, to string, ids []string) error {
	return c.moveOrCopy(ctx, "move", account, from, to, ids)
}

// Copy is Move's non-destructive equivalent.
func (c *Client) Copy(ctx context.Context, account, from, to string, ids []string) error {
	return c.moveOrCopy(ctx, "copy", account, from, to, ids)
}

func (c *Client) moveOrCopy(ctx context.Context, verb, account, from, to string, ids []string) error {
	args := []string{"message", verb}
	if account != "" {
		args = append(args, "--account="+account)
	}
	if from != "" {
		args = append(args, "--from="+from)
	}
	args = append(args, "--to="+to)
	args = append(args, ids...)
	return c.run(ctx, args, nil)
}

// Delete runs `himalaya message delete --account <a> --mailbox <m>
// <ids>...` (moves to trash, or deletes for good when already there).
func (c *Client) Delete(ctx context.Context, account, mailbox string, ids []string) error {
	args := []string{"message", "delete"}
	args = append(args, accountMailboxArgs(account, mailbox)...)
	args = append(args, ids...)
	return c.run(ctx, args, nil)
}
