package himalayacli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"sort"
	"strconv"
	"strings"
)

// The methods here use himalaya's IMAP-specific commands (`himalaya imap
// ...`), for what the shared ones cannot do cheaply: list every UID of a
// mailbox at once, and fetch many messages' structure, or parts of them,
// in one IMAP session. They fail for an account with no IMAP backend.

// IMAPStatus is `himalaya imap status`'s answer for one mailbox.
type IMAPStatus struct {
	Messages    uint64 `json:"messages"`
	UIDNext     uint64 `json:"uid_next"`
	UIDValidity uint64 `json:"uid_validity"`
}

// IMAPStatus runs `himalaya imap status <mailbox> --account <a> --json`:
// the mailbox's counts and UID values, without selecting it.
func (c *Client) IMAPStatus(ctx context.Context, account, mailbox string) (IMAPStatus, error) {
	var st IMAPStatus
	args := []string{"imap", "status", mailbox, "--json"}
	if account != "" {
		args = append(args, "--account="+account)
	}
	err := c.run(ctx, args, &st)
	return st, err
}

type imapSearchWire struct {
	IDs []struct {
		ID uint64 `json:"id"`
	} `json:"ids"`
}

// IMAPUIDs runs `himalaya imap search --mailbox <m> --account <a>
// --json` with no criteria: every UID in the mailbox, ascending.
func (c *Client) IMAPUIDs(ctx context.Context, account, mailbox string) ([]uint64, error) {
	var res imapSearchWire
	args := append([]string{"imap", "search", "--json"}, accountMailboxArgs(account, mailbox)...)
	if err := c.run(ctx, args, &res); err != nil {
		return nil, err
	}
	out := make([]uint64, len(res.IDs))
	for i, id := range res.IDs {
		out[i] = id.ID
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out, nil
}

// BodyPart is one node of a message's MIME structure, as `himalaya imap
// fetch --structure --json` gives it.
type BodyPart struct {
	ContentType string `json:"content_type"`
	// Name is its file name, when it names one.
	Name *string `json:"name"`
	// Size is its size in octets, as encoded.
	Size  *uint64    `json:"size"`
	Parts []BodyPart `json:"parts"`
}

// FetchedEnvelope is a message's envelope, as `himalaya imap fetch
// --envelope --json` gives it.
type FetchedEnvelope struct {
	Date      string   `json:"date"`
	Subject   string   `json:"subject"`
	MessageID string   `json:"message_id"`
	From      []string `json:"from"`
	To        []string `json:"to"`
	Cc        []string `json:"cc"`
}

// FetchedMessage is one message of `himalaya imap fetch --json`.
type FetchedMessage struct {
	UID       uint64           `json:"uid"`
	Size      *uint64          `json:"size"`
	Envelope  *FetchedEnvelope `json:"envelope"`
	Structure *BodyPart        `json:"structure"`
}

type imapFetchWire struct {
	Messages []FetchedMessage `json:"messages"`
}

// IMAPFetchMeta runs `himalaya imap fetch --mailbox <m> --account <a>
// --envelope --structure --size --json <uids>`: what each message is and
// how it is built, never its content. A UID no longer in the mailbox is
// simply missing from the answer.
func (c *Client) IMAPFetchMeta(ctx context.Context, account, mailbox string, uids []uint64) ([]FetchedMessage, error) {
	if len(uids) == 0 {
		return nil, nil
	}
	var res imapFetchWire
	args := append([]string{"imap", "fetch", "--envelope", "--structure", "--size", "--json"},
		accountMailboxArgs(account, mailbox)...)
	args = append(args, UIDSet(uids))
	if err := c.run(ctx, args, &res); err != nil {
		return nil, err
	}
	return res.Messages, nil
}

// IMAPRaw runs `himalaya imap raw --account <a>` with {commands} (each
// tagged and CRLF-terminated) on its standard input, and returns the
// server's verbatim response.
func (c *Client) IMAPRaw(ctx context.Context, account, commands string) ([]byte, error) {
	args := []string{"imap", "raw"}
	if account != "" {
		args = append(args, "--account="+account)
	}
	full := args
	if c.ConfigPath != "" {
		full = append([]string{"-c", c.ConfigPath}, full...)
	}
	cmd := exec.CommandContext(ctx, c.bin(), full...)
	cmd.Stdin = strings.NewReader(commands)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		detail := strings.TrimSpace(stderr.String())
		if errors.As(err, &exitErr) && detail == "" {
			detail = strings.TrimSpace(string(out))
		}
		return nil, fmt.Errorf("himalaya %v: %w: %s", args, err, detail)
	}
	return out, nil
}

// UIDSet is uids (any order) as an IMAP sequence set, runs of
// consecutive UIDs joined into ranges: "1:3,7,9:10".
func UIDSet(uids []uint64) string {
	s := append([]uint64(nil), uids...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	var b strings.Builder
	for i := 0; i < len(s); {
		j := i
		for j+1 < len(s) && s[j+1] <= s[j]+1 {
			j++
		}
		if b.Len() > 0 {
			b.WriteByte(',')
		}
		b.WriteString(strconv.FormatUint(s[i], 10))
		if s[j] != s[i] {
			b.WriteByte(':')
			b.WriteString(strconv.FormatUint(s[j], 10))
		}
		i = j + 1
	}
	return b.String()
}
