package main

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// vimTest runs {script} under a bare Vim and fails on anything but a clean
// report. It needs a `vim` (9.1 or later) on PATH and is skipped without
// one, unless GODA_HIMALAYA_REQUIRE_VIM is set -- which CI sets, so that
// these cannot quietly stop running there.
func vimTest(t *testing.T, script, outVar string, env ...string) string {
	t.Helper()
	required := os.Getenv("GODA_HIMALAYA_REQUIRE_VIM") != ""
	vim, err := exec.LookPath("vim")
	if err != nil {
		if required {
			t.Fatal("vim is not on PATH")
		}
		t.Skip("vim is not on PATH")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, vim, "-u", "NONE", "-i", "NONE", "-N", "-es", "-S", script)
	cmd.Env = append(os.Environ(), append([]string{outVar + "=/dev/stdout"}, env...)...)
	out, err := cmd.CombinedOutput()
	text := strings.TrimSpace(string(out))
	if strings.HasPrefix(text, "SKIP") {
		if required {
			t.Fatal(text)
		}
		t.Skip(text)
	}
	if err != nil {
		t.Fatalf("%v\n%s", err, text)
	}
	return text
}

// TestMailboxViewCases runs test/mailbox_cases.vim: what the merged view's
// Vim side does with an answer once it has one. The answers themselves are
// fixed here -- what they MEAN is mergeSources' and fetchNewSince' own
// business, tested in merge_test.go and fetchnew_test.go.
func TestMailboxViewCases(t *testing.T) {
	t.Log(vimTest(t, "test/mailbox_cases.vim", "GH_CASES_OUT"))
}

// TestEnvelopeListModel runs test/envelope_model.vim: the envelope list's
// Vim side against a mailbox that changes underneath it.
//
// GH_MODEL_SEEDS widens the sweep (go test -run EnvelopeListModel with
// GH_MODEL_SEEDS=500), GH_MODEL_REPLAY re-runs one printed failure.
func TestEnvelopeListModel(t *testing.T) {
	var env []string
	if testing.Short() && os.Getenv("GH_MODEL_SEEDS") == "" {
		env = append(env, "GH_MODEL_SEEDS=5")
	}
	t.Log(vimTest(t, "test/envelope_model.vim", "GH_MODEL_OUT", env...))
}
