package index

import (
	"fmt"
	"sync"

	"search-engine/internal/tokenizer"
)

// Posting is a single entry in a posting list.
// 8 bytes total — compact enough to store millions in memory.
//
// DocID is an internal uint32 (not the SHA-256 hash from the crawler).
// The original hash lives in DocMeta, looked up via docTable[DocID].
type Posting struct {
	DocID uint32 // internal numeric document ID
	TF    uint32 // term frequency — how many times this term appears in this doc
}

// TermEntry holds the posting list and document frequency for a single term.
type TermEntry struct {
	DF       uint32    // document frequency — number of docs containing this term
	Postings []Posting // one entry per document that contains the term
}

// DocMeta stores metadata needed to display search results.
// The inverted index only stores uint32 DocIDs in postings —
// this table maps them back to human-readable info.
//
// ContentOffset and ContentLength point into contents.bin for raw text
// retrieval (used for snippet generation). Content is NOT stored in memory.
type DocMeta struct {
	DocID         uint32 `json:"doc_id"`
	ExternalID    string `json:"external_id"` // original SHA-256 hash from the crawler
	URL           string `json:"url"`
	Title         string `json:"title"`
	Length        int    `json:"length"`         // document content length in tokens
	ContentOffset int64  `json:"content_offset"` // byte offset into contents.bin
	ContentLength int64  `json:"content_length"` // byte length of raw content in contents.bin
}

// IndexStats holds summary statistics about the index.
type IndexStats struct {
	TermCount     int `json:"term_count"`
	DocCount      int `json:"doc_count"`
	TotalPostings int `json:"total_postings"`
}

// Index is the in-memory inverted index.
//
// Dictionary maps each stemmed token to its TermEntry (posting list + DF).
// DocTable maps uint32 DocIDs back to document metadata.
// Pending holds raw content for documents that have not been written to
// contents.bin yet, keyed by DocID. SaveIndex flushes it to disk and drops
// the flushed entries to free memory.
//
// All methods are thread-safe — multiple goroutines can call AddDocument
// concurrently (e.g., from crawler workers via the document channel).
type Index struct {
	mu         sync.RWMutex
	saveMu     sync.Mutex // serializes SaveIndex calls
	dictionary map[string]*TermEntry
	latest     map[string]uint32 // Latest crawl for each URL hash, including restored documents.
	docTable   []DocMeta
	pending    map[uint32]string // content not yet on disk, keyed by DocID
	nextDocID  uint32
	savedDocs  int          // number of docs (prefix of docTable) persisted to disk
	contentDir string       // generation directory holding contents.bin (set after save/load)
	cache      *SearchCache // LRU cache for scored results (invalidated on AddDocument)
}

// NewIndex creates an empty Index ready for document insertion.
func NewIndex() *Index {
	return &Index{
		latest:     make(map[string]uint32),
		dictionary: make(map[string]*TermEntry),
		docTable:   make([]DocMeta, 0),
		pending:    make(map[uint32]string),
		cache:      NewSearchCache(128),
	}
}

// AddDocument tokenizes the title and content, assigns an internal uint32 DocID,
// stores metadata in docTable, and appends postings for each unique term.
//
// The tokenization (CPU-heavy) runs outside the lock. The lock is held
// only for the fast map writes.
//
// Parameters:
//   - externalID: the SHA-256 document hash from the crawler
//   - url: the page URL (for search result display)
//   - title: the page title (indexed and used for search result display)
//   - content: the raw text content to tokenize and index
func (idx *Index) AddDocument(externalID, url, title, content string) {
	// --- Phase 1: Tokenize outside the lock (CPU-heavy) ---
	// The title is indexed along with the body: crawlers often skip the
	// nav/header/footer where a page's name appears, leaving it only in <title>.
	tokens := tokenizer.Tokenize(title + " " + content)

	// Count term frequencies in a local map.
	// This avoids taking the lock once per token.
	termFreqs := make(map[string]uint32)
	for _, tok := range tokens {
		termFreqs[tok]++
	}

	// --- Phase 2: Acquire lock, assign DocID, store metadata + postings ---
	idx.mu.Lock()
	defer idx.mu.Unlock()

	docID := idx.nextDocID
	idx.nextDocID++
	idx.latest[externalID] = docID

	// Store document metadata.
	// ContentOffset/ContentLength are set to 0 here — they'll be
	// populated when SaveIndex writes contents.bin to disk.
	idx.docTable = append(idx.docTable, DocMeta{
		DocID:      docID,
		ExternalID: externalID,
		URL:        url,
		Title:      title,
		Length:     len(tokens),
	})

	// Buffer raw content for later flush to disk.
	idx.pending[docID] = content

	// Append postings for each unique term
	for term, freq := range termFreqs {
		entry, exists := idx.dictionary[term]
		if !exists {
			entry = &TermEntry{
				Postings: make([]Posting, 0, 4),
			}
			idx.dictionary[term] = entry
		}
		entry.Postings = append(entry.Postings, Posting{
			DocID: docID,
			TF:    freq,
		})
		entry.DF++
	}

	// Invalidate search cache — new doc changes scoring results.
	if idx.cache != nil {
		idx.cache.Invalidate()
	}
}

// GetPostings returns the TermEntry (posting list + DF) for a given token.
// The token is run through the same tokenizer pipeline (lowercase + stem)
// so that queries match indexed terms.
//
// Returns nil if the term is not in the index.
func (idx *Index) GetPostings(token string) *TermEntry {
	// Tokenize the query term through the same pipeline as indexed docs.
	// This handles lowercasing, stemming, and stopword filtering.
	terms := tokenizer.Tokenize(token)
	if len(terms) == 0 {
		return nil
	}

	idx.mu.RLock()
	defer idx.mu.RUnlock()

	entry, exists := idx.dictionary[terms[0]]
	if !exists {
		return nil
	}

	// Return a copy to avoid data races if the caller holds the
	// reference while another goroutine adds documents.
	copyEntry := &TermEntry{
		DF:       entry.DF,
		Postings: make([]Posting, len(entry.Postings)),
	}
	copy(copyEntry.Postings, entry.Postings)
	return copyEntry
}

// GetPostingsByTerm returns the TermEntry for an already-stemmed term.
// Use this when you've already tokenized the query yourself.
// Returns nil if the term is not in the index.
func (idx *Index) GetPostingsByTerm(term string) *TermEntry {
	idx.mu.RLock()
	defer idx.mu.RUnlock()

	entry, exists := idx.dictionary[term]
	if !exists {
		return nil
	}

	copyEntry := &TermEntry{
		DF:       entry.DF,
		Postings: make([]Posting, len(entry.Postings)),
	}
	copy(copyEntry.Postings, entry.Postings)
	return copyEntry
}

// GetDocMeta returns the metadata for a document by its internal uint32 ID.
// Returns nil if the ID is out of range.
func (idx *Index) GetDocMeta(docID uint32) *DocMeta {
	idx.mu.RLock()
	defer idx.mu.RUnlock()

	if int(docID) >= len(idx.docTable) {
		return nil
	}

	// Return a copy
	meta := idx.docTable[docID]
	return &meta
}

// Terms returns all terms in the dictionary.
// Useful for debugging and iteration.
func (idx *Index) Terms() []string {
	idx.mu.RLock()
	defer idx.mu.RUnlock()

	terms := make([]string, 0, len(idx.dictionary))
	for term := range idx.dictionary {
		terms = append(terms, term)
	}
	return terms
}

// Stats returns summary statistics about the index.
func (idx *Index) Stats() IndexStats {
	idx.mu.RLock()
	defer idx.mu.RUnlock()

	totalPostings := 0
	for _, entry := range idx.dictionary {
		totalPostings += len(entry.Postings)
	}

	return IndexStats{
		TermCount:     len(idx.dictionary),
		DocCount:      len(idx.docTable),
		TotalPostings: totalPostings,
	}
}

// Dirty reports whether the index holds documents that are not on disk yet.
func (idx *Index) Dirty() bool {
	idx.mu.RLock()
	defer idx.mu.RUnlock()
	return len(idx.docTable) > idx.savedDocs
}

// GetDocContent reads a document's raw content from the pending buffer
// (not yet saved) or from contents.bin on disk (after save).
// Returns empty string if content is not available.
func (idx *Index) GetDocContent(docID uint32) string {
	content, _ := idx.ReadDocContent(docID)
	return content
}

// DocumentIDs takes a snapshot without holding the index lock during RPCs.
func (idx *Index) DocumentIDs() []string {
	idx.mu.RLock()
	defer idx.mu.RUnlock()
	ids := make([]string, 0, len(idx.latest))
	for id := range idx.latest {
		ids = append(ids, id)
	}
	return ids
}

func (idx *Index) LatestDocument(id string) (DocMeta, bool) {
	idx.mu.RLock()
	defer idx.mu.RUnlock()
	n, ok := idx.latest[id]
	if !ok {
		return DocMeta{}, false
	}
	return idx.docTable[n], true
}

func (idx *Index) ReadDocContent(docID uint32) (string, error) {
	idx.mu.RLock()
	defer idx.mu.RUnlock()

	if int(docID) >= len(idx.docTable) {
		return "", fmt.Errorf("unknown document %d", docID)
	}

	// Content not flushed to disk yet.
	if content, ok := idx.pending[docID]; ok {
		return content, nil
	}

	// Otherwise, read from disk.
	meta := idx.docTable[docID]
	if idx.contentDir == "" || meta.ContentLength == 0 {
		return "", nil
	}

	return readDocContent(idx.contentDir, meta.ContentOffset, meta.ContentLength)
}
