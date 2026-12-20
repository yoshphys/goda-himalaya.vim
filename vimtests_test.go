package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// vimTest runs {script} under a bare Vim in Ex mode (-es) and fails on
// anything but a clean report. It needs a `vim` (9.1 or later) on PATH and
// is skipped without one, unless GODA_HIMALAYA_REQUIRE_VIM is set -- which
// CI sets, so that these cannot quietly stop running there.
func vimTest(t *testing.T, script, outVar string, env ...string) string {
	return runVimTest(t, false, script, outVar, env...)
}

// vimScreenTest is vimTest with Vim drawing a screen (--not-a-term, no
// terminal needed): Ex mode keeps no top line, so only here does what a
// window shows get checked. The report goes to a file, the screen's own
// output being on stdout.
func vimScreenTest(t *testing.T, script, outVar string, env ...string) string {
	return runVimTest(t, true, script, outVar, env...)
}

func runVimTest(t *testing.T, screen bool, script, outVar string, env ...string) string {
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
	out := "/dev/stdout"
	args := []string{"-u", "NONE", "-i", "NONE", "-N", "-es", "-S", script}
	if screen {
		out = filepath.Join(t.TempDir(), "report")
		args = []string{"--not-a-term", "-u", "NONE", "-i", "NONE", "-N", "-S", script}
	}
	cmd := exec.CommandContext(ctx, vim, args...)
	cmd.Env = append(os.Environ(), append([]string{outVar + "=" + out}, env...)...)
	combined, err := cmd.CombinedOutput()
	if screen {
		report, readErr := os.ReadFile(out)
		if readErr != nil && err == nil {
			err = readErr
		}
		if err != nil && len(bytes.TrimSpace(report)) == 0 {
			// Whatever Vim itself said, for a run that never got as far
			// as a report.
			report = append([]byte("--- no report; vim's own output ---\n"), combined...)
		}
		combined = report
	}
	text := strings.TrimSpace(string(combined))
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

// TestBundleCases runs test/bundle_cases.vim: what the merged view's
// Vim side does with an answer once it has one. The answers themselves are
// fixed here -- what they MEAN is mergeSources' and fetchNewSince' own
// business, tested in merge_test.go and fetchnew_test.go.
func TestBundleCases(t *testing.T) {
	t.Log(vimTest(t, "test/bundle_cases.vim", "GH_CASES_OUT"))
}

// TestBundleCasesOnScreen runs them again with a screen, where each
// window's top line lands (scrolling up to new mail) is checked too.
func TestBundleCasesOnScreen(t *testing.T) {
	t.Log(vimScreenTest(t, "test/bundle_cases.vim", "GH_CASES_OUT"))
	t.Log(vimScreenTest(t, "test/bundle_cases.vim", "GH_CASES_OUT", "GH_HEADER=none"))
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

// TestIndexedCases runs test/indexed_cases.vim: the preview showing the
// full-text index's copy of a message while it is fetched, and a compose
// buffer completing recipients, under both header modes.
func TestIndexedCases(t *testing.T) {
	t.Log(vimTest(t, "test/indexed_cases.vim", "GH_CASES_OUT"))
	t.Log(vimTest(t, "test/indexed_cases.vim", "GH_CASES_OUT", "GH_HEADER=none"))
}

// TestIndexedCasesOnScreen runs them again with a screen, where the line
// the preview is scrolled to is checked too.
func TestIndexedCasesOnScreen(t *testing.T) {
	t.Log(vimScreenTest(t, "test/indexed_cases.vim", "GH_CASES_OUT"))
	t.Log(vimScreenTest(t, "test/indexed_cases.vim", "GH_CASES_OUT", "GH_HEADER=none"))
}
