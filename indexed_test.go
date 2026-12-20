package main

import (
	"testing"

	"github.com/yoshphys/goda-himalaya.vim/himalayacli"
)

// A mailbox's role decides whether it is a sent one; with no role known,
// its name does.
func TestRoleCacheSent(t *testing.T) {
	c := newRoleCache()
	c.remember("a", []himalayacli.Mailbox{
		{Name: "Outbox", Role: "Sent"},
		{Name: "Sent Items", Role: "trash"},
		{Name: "Sent Messages"},
	})
	for _, tc := range []struct {
		account, mailbox string
		want             bool
	}{
		{"a", "Outbox", true},
		{"a", "Sent Items", false},
		{"a", "Sent Messages", true},
		{"a", "INBOX", false},
		{"b", "[Gmail]/Sent Mail", true},
		{"b", "Archive/Sent", true},
		{"b", "Presentations", false},
	} {
		if got := c.sent(tc.account, tc.mailbox); got != tc.want {
			t.Errorf("sent(%q, %q) = %v, want %v", tc.account, tc.mailbox, got, tc.want)
		}
	}
	var none *roleCache
	none.remember("a", nil)
	if !none.sent("a", "Sent") || none.sent("a", "INBOX") {
		t.Error("a nil cache goes by the name")
	}
}

func TestFormatAddress(t *testing.T) {
	for _, tc := range []struct{ name, address, want string }{
		{"", "a@example.com", "a@example.com"},
		{"a@example.com", "a@example.com", "a@example.com"},
		{"Alice Liddell", "a@example.com", "Alice Liddell <a@example.com>"},
		{"Liddell, Alice", "a@example.com", `"Liddell, Alice" <a@example.com>`},
		{`Al "Ice"`, "a@example.com", `"Al \"Ice\"" <a@example.com>`},
		{"山田 太郎", "a@example.com", "山田 太郎 <a@example.com>"},
	} {
		if got := formatAddress(tc.name, tc.address); got != tc.want {
			t.Errorf("formatAddress(%q, %q) = %q, want %q", tc.name, tc.address, got, tc.want)
		}
	}
}
