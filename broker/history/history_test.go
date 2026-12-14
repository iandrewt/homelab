package history_test

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/iandrewt/homelab/broker/history"
)

// A repository served as GitHub serves one: partial clones allowed, a merged branch, and one that isn't.
func TestACommitIsOnMainOnlyIfMainReachesIt(t *testing.T) {
	repo := t.TempDir()
	git := func(args ...string) string {
		cmd := exec.Command("git", args...)
		cmd.Dir = repo
		cmd.Env = append(os.Environ(), "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1",
			"GIT_AUTHOR_NAME=a", "GIT_AUTHOR_EMAIL=a@example.com", "GIT_COMMITTER_NAME=a", "GIT_COMMITTER_EMAIL=a@example.com")
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("git %v: %v", args, err)
		}
		return strings.TrimSpace(string(out))
	}
	commit := func(message string) string {
		git("commit", "-q", "--allow-empty", "-m", message)
		return git("rev-parse", "HEAD")
	}
	git("init", "-q", "-b", "main")
	git("config", "uploadpack.allowFilter", "true")
	first := commit("first")
	git("switch", "-q", "-c", "merged")
	merged := commit("merged")
	git("switch", "-q", "-c", "elsewhere")
	elsewhere := commit("elsewhere")
	git("switch", "-q", "main")
	commit("second")
	git("merge", "-q", "--no-ff", "-m", "merge", "merged")

	main := history.Main{URL: "file://" + repo}
	for _, on := range []string{first, merged} {
		if err := main.Has(context.Background(), on); err != nil {
			t.Errorf("%s: %v", on, err)
		}
	}
	if err := main.Has(context.Background(), elsewhere); !errors.Is(err, history.ErrNotOnMain) {
		t.Errorf("a branch's commit: %v", err)
	}
}
