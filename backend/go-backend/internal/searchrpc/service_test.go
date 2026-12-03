package searchrpc

import (
	"context"
	"strings"
	"testing"

	"search-engine/internal/index"
	pb "search-engine/internal/rpcpb"
)

// A recrawl appends a numeric posting ID in the original engine. The vector
// index addresses the newest content by URL hash, even after a restart.
func TestLatestCrawlBeforeAndAfterRestart(t *testing.T) {
	idx := index.NewIndex()
	idx.AddDocument("url-hash", "https://example.org", "Old", "old content")
	idx.AddDocument("url-hash", "https://example.org", "Updated", "current content")
	check := func(idx *index.Index) {
		t.Helper()
		s := service{idx: idx}
		if ids := idx.DocumentIDs(); len(ids) != 1 || ids[0] != "url-hash" {
			t.Fatalf("unexpected IDs %v", ids)
		}
		doc, err := s.GetDocument(context.Background(), &pb.DocumentRequest{
			ExternalId: "url-hash", IncludeContent: true, Query: "current",
		})
		if err != nil || doc.Title != "Updated" || doc.Content != "current content" || doc.Snippet != "<mark>current</mark> content" {
			t.Fatalf("GetDocument returned %v, %v", doc, err)
		}
	}
	check(idx)
	dir := t.TempDir()
	if err := index.SaveIndex(idx, dir); err != nil {
		t.Fatal(err)
	}
	restored, err := index.LoadIndex(dir)
	if err != nil {
		t.Fatal(err)
	}
	check(restored)
}

func TestSnippetFromUnicodeDocument(t *testing.T) {
	idx := index.NewIndex()
	idx.AddDocument("unicode", "https://example.org", "Unicode", strings.Repeat("Ⱥ", 400)+" target")
	s := service{idx: idx}
	doc, err := s.GetDocument(context.Background(), &pb.DocumentRequest{ExternalId: "unicode", Query: "target"})
	if err != nil || doc.Snippet == "" {
		t.Fatalf("GetDocument returned %v, %v", doc, err)
	}
}
