// Package history says whether a commit is on a repository's main, from its commits alone: a partial fetch
// over git's smart HTTP, with no token and no API's rate limit.
package history

import (
	"context"
	"errors"
	"fmt"

	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/format/packfile"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/go-git/go-git/v5/plumbing/protocol/packp"
	"github.com/go-git/go-git/v5/plumbing/protocol/packp/capability"
	"github.com/go-git/go-git/v5/plumbing/transport"
	"github.com/go-git/go-git/v5/plumbing/transport/client"
	"github.com/go-git/go-git/v5/storage/memory"
)

var ErrNotOnMain = errors.New("not on main")

type Main struct {
	URL string
}

func (m Main) Has(ctx context.Context, commit string) error {
	endpoint, err := transport.NewEndpoint(m.URL)
	if err != nil {
		return err
	}
	git, err := client.NewClient(endpoint)
	if err != nil {
		return err
	}
	session, err := git.NewUploadPackSession(endpoint, nil)
	if err != nil {
		return err
	}
	defer session.Close()
	refs, err := session.AdvertisedReferencesContext(ctx)
	if err != nil {
		return err
	}
	head, ok := refs.References["refs/heads/main"]
	if !ok {
		return fmt.Errorf("%s has no main", m.URL)
	}
	request := packp.NewUploadPackRequestFromCapabilities(refs.Capabilities)
	request.Wants = []plumbing.Hash{head}
	request.Filter = packp.FilterTreeDepth(0)
	if err := request.Capabilities.Set(capability.Filter); err != nil {
		return err
	}
	// The pack alone, not multiplexed with progress
	request.Capabilities.Delete(capability.Sideband64k)
	request.Capabilities.Delete(capability.Sideband)
	response, err := session.UploadPack(ctx, request)
	if err != nil {
		return err
	}
	defer response.Close()
	commits := memory.NewStorage()
	if err := packfile.UpdateObjectStorage(commits, response); err != nil {
		return err
	}
	want := plumbing.NewHash(commit)
	seen := map[plumbing.Hash]bool{}
	for queue := []plumbing.Hash{head}; len(queue) > 0; queue = queue[1:] {
		if queue[0] == want {
			return nil
		}
		if seen[queue[0]] {
			continue
		}
		seen[queue[0]] = true
		c, err := object.GetCommit(commits, queue[0])
		if err != nil {
			return fmt.Errorf("main's history: %w", err)
		}
		queue = append(queue, c.ParentHashes...)
	}
	return fmt.Errorf("%w: %.12s", ErrNotOnMain, commit)
}
