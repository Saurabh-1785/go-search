package crawljob

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/Saurabh-1785/gocrawl/extractor"
)

// site serves a home page linking to /a, /b and /c.
func site(t *testing.T) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		switch r.URL.Path {
		case "/":
			fmt.Fprint(w, `<html><head><title>Home</title></head><body><p>home page text</p>
				<a href="/a">a</a> <a href="/b">b</a> <a href="/c">c</a></body></html>`)
		case "/a", "/b", "/c":
			fmt.Fprintf(w, `<html><head><title>%s</title></head><body><p>page %s text</p></body></html>`, r.URL.Path, r.URL.Path)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func runJob(t *testing.T, jm *Manager, req Request) Job {
	t.Helper()
	if err := req.Normalize(); err != nil {
		t.Fatal(err)
	}
	id, err := jm.Start(req, func(extractor.Document) {}, nil)
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		if job := jm.Get(id); job.FinishedAt != nil {
			if job.Status != StatusCompleted {
				t.Fatalf("job failed: %s", job.Error)
			}
			return *job
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatal("crawl did not finish")
	return Job{}
}

func TestUnvisitedURLsAreSavedAndResumed(t *testing.T) {
	srv := site(t)
	jm := NewManager(1, 10, t.TempDir())

	// Page limit 1: only the home page is visited, its 3 links are saved.
	first := runJob(t, jm, Request{URL: srv.URL, Depth: 1, MaxPages: 1, Workers: 1})
	if first.Resumed || first.Result.PagesVisited != 1 || first.Result.PendingURLs != 3 {
		t.Fatalf("first crawl: resumed=%v %+v", first.Resumed, *first.Result)
	}
	sites, err := jm.Pending(2)
	if err != nil {
		t.Fatal(err)
	}
	if len(sites) != 1 || sites[0].Count != 3 || len(sites[0].URLs) != 2 || sites[0].PagesDone != 1 {
		t.Fatalf("pending after first crawl: %+v", sites)
	}

	// Resume with 2 more pages, using the saved (normalized) seed.
	second := runJob(t, jm, Request{URL: sites[0].Seed, Depth: 1, MaxPages: 2, Workers: 1, Resume: true})
	if !second.Resumed || second.Result.PagesVisited != 2 || second.Result.PendingURLs != 1 {
		t.Fatalf("second crawl: resumed=%v %+v", second.Resumed, *second.Result)
	}

	// Resume again: the last URL is visited and the saved state is removed.
	third := runJob(t, jm, Request{URL: srv.URL + "/", Depth: 1, MaxPages: 5, Workers: 1, Resume: true})
	if third.Result.PagesVisited != 1 || third.Result.PendingURLs != 0 {
		t.Fatalf("third crawl: %+v", *third.Result)
	}
	if sites, _ := jm.Pending(10); len(sites) != 0 {
		t.Fatalf("nothing should be pending: %+v", sites)
	}
	if err := jm.Discard(srv.URL); !errors.Is(err, ErrNoPending) {
		t.Fatalf("Discard: want ErrNoPending, got %v", err)
	}
}

func TestDiscardAndBusySeed(t *testing.T) {
	srv := site(t)
	jm := NewManager(2, 10, t.TempDir())
	runJob(t, jm, Request{URL: srv.URL, Depth: 1, MaxPages: 1, Workers: 1})

	// A running crawl of the same seed blocks a second crawl and a discard.
	key, _ := seedKey(srv.URL)
	jm.busy[jm.checkpointPath(key)] = "other"
	if _, err := jm.Start(Request{URL: srv.URL + "/#top"}, func(extractor.Document) {}, nil); !errors.Is(err, ErrSeedBusy) {
		t.Fatalf("Start: want ErrSeedBusy, got %v", err)
	}
	if err := jm.Discard(srv.URL); !errors.Is(err, ErrSeedBusy) {
		t.Fatalf("Discard: want ErrSeedBusy, got %v", err)
	}
	delete(jm.busy, jm.checkpointPath(key))

	if err := jm.Discard(srv.URL); err != nil {
		t.Fatal(err)
	}
	if sites, _ := jm.Pending(10); len(sites) != 0 {
		t.Fatalf("discarded site still listed: %+v", sites)
	}
}
