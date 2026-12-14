package crawljob

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/Saurabh-1785/gocrawl/urlutil"
)

// A crawl that stops before it runs out of links (page limit reached, server
// shutdown) leaves a gocrawl checkpoint: the URLs it found but did not visit.
// There is one checkpoint file per seed, named after the seed's normalized
// key, so a later crawl of the same seed can resume from it.

// ErrSeedBusy is returned when a crawl of the same seed is already running:
// two crawls would overwrite each other's checkpoint.
var ErrSeedBusy = errors.New("a crawl of this site is already running")

// ErrNoPending is returned by Discard when the seed has no saved URLs.
var ErrNoPending = errors.New("no unvisited URLs saved for this site")

// PendingURL is a URL a crawl discovered but did not visit.
type PendingURL struct {
	URL   string `json:"url"`
	Depth int    `json:"depth"`
}

// PendingSite lists the unvisited URLs saved for one seed.
type PendingSite struct {
	Seed      string       `json:"seed"`
	SavedAt   time.Time    `json:"saved_at"`
	PagesDone int          `json:"pages_done"` // pages crawled over all runs
	Count     int          `json:"count"`      // unvisited URLs saved
	URLs      []PendingURL `json:"urls"`       // the first limit of them
	Running   bool         `json:"running"`
}

// checkpoint mirrors the fields of gocrawl's checkpoint file that we read.
type checkpoint struct {
	Seed    string       `json:"seed"`
	SavedAt time.Time    `json:"saved_at"`
	Done    int          `json:"done"`
	Queue   []PendingURL `json:"queue"`
}

// seedKey normalizes a seed the way gocrawl does for its checkpoint, so
// "https://go.dev", "https://go.dev/" and "https://GO.dev/#x" share a file.
func seedKey(raw string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return "", fmt.Errorf("invalid seed URL: %w", err)
	}
	u.Fragment = ""
	u.RawFragment = ""
	return urlutil.NormalizeURL(u.String())
}

// checkpointPath returns the checkpoint file for a seed key, or "" when
// checkpoints are disabled. The name is a hash: no path tricks possible.
func (jm *Manager) checkpointPath(key string) string {
	if jm.checkpointDir == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(key))
	return filepath.Join(jm.checkpointDir, hex.EncodeToString(sum[:12])+".json")
}

func readCheckpoint(path string) (checkpoint, error) {
	var cp checkpoint
	data, err := os.ReadFile(path)
	if err != nil {
		return cp, err
	}
	if err := json.Unmarshal(data, &cp); err != nil {
		return cp, fmt.Errorf("checkpoint %s is corrupt: %w", filepath.Base(path), err)
	}
	return cp, nil
}

// pendingCount returns how many unvisited URLs the checkpoint at path holds
// (0 if the crawl finished and gocrawl removed it).
func pendingCount(path string) int {
	if path == "" {
		return 0
	}
	cp, err := readCheckpoint(path)
	if err != nil {
		return 0
	}
	return len(cp.Queue)
}

// Pending lists every seed with saved unvisited URLs, newest first, with at
// most limit URLs each.
func (jm *Manager) Pending(limit int) ([]PendingSite, error) {
	sites := []PendingSite{}
	if jm.checkpointDir == "" {
		return sites, nil
	}
	paths, err := filepath.Glob(filepath.Join(jm.checkpointDir, "*.json"))
	if err != nil {
		return nil, err
	}

	jm.mu.RLock()
	busy := make(map[string]bool, len(jm.busy))
	for p := range jm.busy {
		busy[p] = true
	}
	jm.mu.RUnlock()

	for _, path := range paths {
		cp, err := readCheckpoint(path)
		if err != nil || len(cp.Queue) == 0 {
			continue // gocrawl writes atomically; skip anything unreadable
		}
		urls := cp.Queue
		if len(urls) > limit {
			urls = urls[:limit]
		}
		sites = append(sites, PendingSite{
			Seed:      cp.Seed,
			SavedAt:   cp.SavedAt,
			PagesDone: cp.Done,
			Count:     len(cp.Queue),
			URLs:      urls,
			Running:   busy[path],
		})
	}
	sort.Slice(sites, func(a, b int) bool { return sites[a].SavedAt.After(sites[b].SavedAt) })
	return sites, nil
}

// Discard deletes the saved unvisited URLs of a seed.
func (jm *Manager) Discard(seed string) error {
	key, err := seedKey(seed)
	if err != nil {
		return err
	}
	path := jm.checkpointPath(key)
	if path == "" {
		return ErrNoPending
	}
	// Hold the lock so a crawl of this seed cannot start mid-delete.
	jm.mu.Lock()
	defer jm.mu.Unlock()
	if _, running := jm.busy[path]; running {
		return ErrSeedBusy
	}
	if err := os.Remove(path); errors.Is(err, os.ErrNotExist) {
		return ErrNoPending
	} else if err != nil {
		return err
	}
	return nil
}
