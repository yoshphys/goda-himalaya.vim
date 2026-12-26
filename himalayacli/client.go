package himalayacli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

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

// waitDelay is how long a himalaya process's output is still waited for
// once the process is gone, whether it exited or was killed because its
// context ended (exec.Cmd.WaitDelay).
//
// Reading that output ends only when everything holding the other end of
// its pipe has let go, and that can be a process himalaya started and
// left behind (a command run for a password, a helper that stays up): a
// call would then go on waiting on a himalaya already killed, for as long
// as that process lives, and no bound put on the context would hold. The
// himalaya process is the only one whose output is wanted, and it has
// written all it will by then, so a second is ample.
const waitDelay = time.Second

// callTimeoutKey is the context key WithCallTimeout stores its bound under.
type callTimeoutKey struct{}

// WithCallTimeout is {ctx} with a bound on every himalaya process started
// under it: each one gets {bound} of its own, counted from when it is
// started, and is killed once that has passed, the call that started it
// failing with a *TimeoutError. A {bound} of zero or less means none,
// which is also what a context that never went through here has.
//
// A bound on each process rather than a deadline on {ctx} itself, because
// one call of this package may be many processes: Envelopes and Search
// read every message that has no date after the listing itself
// (fillMissingDates). A deadline over all of them fails a server that
// answers every one of them, only not fast enough for that many; a bound
// on each fails only a server that stopped answering, and does so on the
// first process it leaves without an answer.
//
// Carried by the context rather than set on the Client because it belongs
// to the request being served, as a deadline does: one Client serves
// every account, each with a bound of its own, next to callers that set
// none (sending, attachments, the full-text index), and the context is
// what already reaches every process a call starts.
func WithCallTimeout(ctx context.Context, bound time.Duration) context.Context {
	return context.WithValue(ctx, callTimeoutKey{}, bound)
}

// callTimeout is the bound WithCallTimeout put on {ctx}: zero or less
// for none.
func callTimeout(ctx context.Context) time.Duration {
	bound, _ := ctx.Value(callTimeoutKey{}).(time.Duration)
	return bound
}

// TimeoutError is what a call fails with when a himalaya process it
// started did not answer within Bound, the bound WithCallTimeout set.
// Not what it fails with when the context itself ended first: that
// error is the context's own.
type TimeoutError struct {
	Bound time.Duration
}

// Error says that no answer came and within how long, in whole seconds
// when the bound is that ("no answer within 90s", as the option that
// sets it is written), else as time.Duration writes itself.
func (e *TimeoutError) Error() string {
	if e.Bound%time.Second == 0 {
		return fmt.Sprintf("no answer within %ds", e.Bound/time.Second)
	}
	return fmt.Sprintf("no answer within %s", e.Bound)
}

// command is the himalaya invocation for {args} under {ctx}, which kills
// the process when it ends: the binary, the config path if one is set,
// and waitDelay. With a bound on {ctx} (WithCallTimeout) the process is
// killed once that has passed as well.
//
// The second return value is to be called with the error the process
// ended with (output does): it releases the bound's timer and, when the
// process was killed for the bound and not because {ctx} ended, answers
// with a *TimeoutError in that error's place.
func (c *Client) command(ctx context.Context, args []string) (*exec.Cmd, func(error) error) {
	full := args
	if c.ConfigPath != "" {
		full = append([]string{"-c", c.ConfigPath}, full...)
	}
	runCtx, done := ctx, func(err error) error { return err }
	if bound := callTimeout(ctx); bound > 0 {
		boundCtx, cancel := context.WithTimeout(ctx, bound)
		runCtx = boundCtx
		done = func(err error) error {
			defer cancel()
			if err != nil && ctx.Err() == nil && errors.Is(boundCtx.Err(), context.DeadlineExceeded) {
				return &TimeoutError{Bound: bound}
			}
			return err
		}
	}
	cmd := exec.CommandContext(runCtx, c.bin(), full...)
	cmd.WaitDelay = waitDelay
	return cmd, done
}

// output runs {cmd} and returns what it wrote to its standard output, as
// cmd.Output() does, except that a himalaya which exited successfully is
// not failed for something else having kept its output open past
// waitDelay (exec.ErrWaitDelay): what it wrote is its whole answer. The
// error goes through {done}, command's second return value.
func output(cmd *exec.Cmd, done func(error) error) ([]byte, error) {
	out, err := cmd.Output()
	if errors.Is(err, exec.ErrWaitDelay) {
		err = nil
	}
	return out, done(err)
}

// run runs himalaya with {args} under {ctx} and decodes the JSON it
// answers with into {out}, unless that is nil. An error names the
// arguments and carries whatever himalaya itself said, except a
// *TimeoutError, which is returned as it is: himalaya said nothing.
func (c *Client) run(ctx context.Context, args []string, out any) error {
	stdout, err := output(c.command(ctx, args))
	if err != nil {
		var timeout *TimeoutError
		if errors.As(err, &timeout) {
			return err
		}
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
	if err := c.fillMissingDates(ctx, account, mailbox, out); err != nil {
		return nil, fmt.Errorf("himalaya %v: filling in dates: %w", args, err)
	}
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
	if err := c.fillMissingDates(ctx, account, mailbox, out); err != nil {
		return nil, fmt.Errorf("himalaya %v: filling in dates: %w", args, err)
	}
	return out, nil
}

// fillMissingDates backfills envelopes whose Date himalaya itself
// reported empty (envelope list/search's own "date" can be null, e.g. a
// message with no Date header at all, sent by some broken or
// script-driven client) from their raw bytes' topmost Received header
// (mailmime.FallbackDate), best effort: one that still yields nothing is
// left empty rather than failing the whole list.
//
// Not so once {ctx} has ended, whose error is returned instead: every
// read from then on fails without having been tried, so the dates left
// empty say nothing about the messages. A caller taking such a list for
// an answer would sort those rows last, and keep doing so for as long as
// it kept the list.
//
// Nor when a read got no answer within the bound {ctx} carries
// (WithCallTimeout, a *TimeoutError), which is returned too: the server
// has stopped answering, and going on would wait the bound out again for
// every message still without a date, only to hand back that same list.
// Each read has the bound to itself, so however many messages lack a
// date, a server that answers every read in time is never failed for
// there being many.
func (c *Client) fillMissingDates(ctx context.Context, account, mailbox string, envelopes []Envelope) error {
	for i := range envelopes {
		if envelopes[i].Date != "" {
			continue
		}
		raw, err := c.Read(ctx, account, mailbox, envelopes[i].ID, false)
		if err != nil {
			if ctxErr := ctx.Err(); ctxErr != nil {
				return ctxErr
			}
			var timeout *TimeoutError
			if errors.As(err, &timeout) {
				return err
			}
			continue
		}
		envelopes[i].Date = mailmime.FallbackDate(raw)
	}
	return nil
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
