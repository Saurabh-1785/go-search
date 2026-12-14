# GoSearch

GoSearch crawls websites and offers two ways to search the resulting index. **Search** calls the original Go BM25 engine. **Search with AI** calls a Python service that retrieves BM25 candidates over gRPC, searches Gemini embeddings in pgvector, and combines both rankings with Reciprocal Rank Fusion.

| Directory | Responsibility |
| --- | --- |
| `backend/go-backend/` | Crawler, tokenizer, inverted index, compression, LRU, BM25, REST API and internal gRPC server |
| `backend/python-backend/` | FastAPI, Gemini embeddings, vector synchronization, hybrid retrieval and evaluation |
| `backend/proto/` | Shared gRPC contract and bindings generator |
| `frontend/` | React, TypeScript and Vite search application |
| `deployement/` | Dockerfiles, Compose, frontend proxy and full-stack Azure Container Apps deployment |

## Run with Docker Compose

From the repository root, copy the settings template, then set a database password and a Gemini API key in `deployement/.env`. Set `ADMIN_API_KEY` to a secret of at least 16 characters to crawl pages. Without a Gemini key, the hybrid endpoint returns BM25 results with a fallback notice.

```sh
cp deployement/.env.example deployement/.env
# Edit deployement/.env, then start the services
docker compose -f deployement/compose.yaml up --build
```

Open **http://localhost:5173**. Compose starts three backend containers (Go, Python and PostgreSQL with pgvector) and serves the frontend through Nginx. Go REST listens on port 8080, FastAPI on 8000. gRPC and PostgreSQL are internal to the Compose network. Named volumes persist the Go index and vector database.

For classic search alone, run `docker compose -f deployement/compose.yaml up --build go frontend`. This starts the Go API and browser UI without database or Gemini credentials.

A new Compose volume starts empty. To index pages, export the same admin key used by the Go service, then run a crawl and check its job status.

```sh
curl -X POST http://localhost:8080/crawl \
  -H "Authorization: Bearer $ADMIN_API_KEY" -H 'Content-Type: application/json' \
  -d '{"url":"https://go.dev","depth":2,"max_pages":50}'
curl -H "Authorization: Bearer $ADMIN_API_KEY" http://localhost:8080/crawl/jobs
```

The Go service also accepts existing indexes, including the legacy flat format. For native development place the complete `data/index/` directory under `backend/go-backend/`, or point `DATA_DIR` at its parent. The [Go service reference](backend/go-backend/README.md) describes existing routes, rate limits, persistence and profiling. The [Azure guide](deployement/README.md) deploys the whole stack to Azure Container Apps.

## Local development

Run each process in its own terminal, starting at the repository root.

```sh
cd backend/go-backend
go run ./cmd/gosearch
```

For Python, use Python 3.13 and a PostgreSQL database with pgvector installed. The database user needs permission to create the extension on first sync, or an administrator can create it beforehand. Supply the Gemini key in the Python process environment.

```sh
cd backend/python-backend
python3 -m venv .venv
. .venv/bin/activate
pip install -r requirements.txt
export DATABASE_URL='postgresql://localhost/gosearch'
# Set GEMINI_API_KEY in this shell to enable semantic retrieval.
uvicorn app:app --port 8000 --no-access-log
```

```sh
cd frontend
npm ci
npm run dev
```

Use Node 22 or later. Vite proxies `/api/go` to port 8080 and `/api/ai` to 8000. Set the public base URLs in `frontend/.env` using the names in `frontend/.env.example` when hosting behind another same-origin proxy. Run `npm run build` for the production assets.

## Retrieval and synchronization

The Go crawler hashes the normalized URL to produce a stable external ID. Go stores the original content in its pending buffer or persisted `contents.bin`. The same numeric posting IDs, saved index format, concurrent BM25 scorer and result cache serve classic and gRPC keyword requests.

On startup and every 300 seconds, a configured Python instance lists the latest crawl of each external ID over gRPC and hashes its title and content. Changed text is split into UTF-8-safe chunks with a conservative byte budget. Python requests 768 dimensions from `gemini-embedding-001` with the `RETRIEVAL_DOCUMENT` task and L2-normalizes each vector. It replaces all chunks of a changed document in one transaction. Unchanged documents reuse their vectors. A completed pass removes IDs missing from Go. A database session lock serializes simultaneous sync runs. Set `SYNC_INTERVAL_SECONDS=0` for manual synchronization. [Gemini embedding API](https://ai.google.dev/gemini-api/docs/embeddings)

Hybrid search runs gRPC keyword retrieval alongside a `RETRIEVAL_QUERY` embedding and exact pgvector cosine search. Each document contributes its closest chunk. Python merges lists by external ID and sums `1 / (RRF_K + rank)` for every list containing the document, starting at rank 1. Semantic-only hits obtain their titles, URLs and snippets from Go. The UI shows available scores under **Ranking Details**. **Compare Results** displays each mode’s returned top ten, shared and unique documents, ranks and elapsed time.

| Setting | Default | Service |
| --- | --- | --- |
| `GRPC_ADDR` | `127.0.0.1:50051` | Go, internal listen address |
| `GO_GRPC_TARGET` | `127.0.0.1:50051` | Python, Go server address |
| `DATABASE_URL`, `GEMINI_API_KEY` | Unset | Python, vector storage and embedding credentials |
| `CANDIDATE_LIMIT` | 50 | Python, candidates per ranking (1–100, raised to requested K if needed) |
| `RRF_K` | 60 | Python, positive fusion constant |
| `SYNC_INTERVAL_SECONDS` | 300 | Python, delay between completed sync attempts |

```sh
curl 'http://localhost:8080/search?q=database%2Fsql&k=5'
curl 'http://localhost:8000/search?q=database%2Fsql&k=5'
# Trigger one synchronization pass inside the Compose environment
docker compose -f deployement/compose.yaml exec ai python app.py
```

Both search endpoints return `query`, `results` and `time_taken_ms`. Classic retains its existing `score`, `total_hits` and `cache_hit` fields. Hybrid returns `fallback` and the available `bm25_rank`, `bm25_score`, `semantic_rank`, `cosine_similarity` and `rrf_score` per result. Gemini or database failure yields `fallback: true` with the available BM25 ranking. A Go retrieval failure yields HTTP 503. Neither API exposes offset pagination.

## Evaluation

The [six relevance judgments](backend/python-backend/judgments.json) cover keyword and meaning-based queries against pages on go.dev. On the existing 37-page local index, a single six-query BM25 run through the Python gRPC client measured **Precision@5 0.1333**, **NDCG@5 0.5218** and **19.62 ms mean latency**. Latency includes gRPC and snippet retrieval. Precision uses a fixed denominator of five, with one or two labeled relevant URLs per query.

For a comparable three-way run, first sync the same corpus with a live Gemini key, then run the evaluator. It reports macro-average binary Precision@K, NDCG@K and wall-clock latency for each mode. A fallback response stops the hybrid benchmark. Live semantic and hybrid figures are pending Gemini-backed measurement.

```sh
docker compose -f deployement/compose.yaml exec ai python evaluate.py --k 5
# Or, from an activated local Python service environment
python evaluate.py --modes classic --k 5
```

## Developer checks

```sh
(cd backend/go-backend && go test -race ./...)
(cd backend/python-backend && .venv/bin/python -m unittest discover)
(cd frontend && npm run build)
```

The generated Go and Python bindings are checked in. To regenerate after editing the shared contract, put `protoc-gen-go@v1.36.6` and `protoc-gen-go-grpc@v1.5.1` on PATH, activate the Python environment, install `grpcio-tools==1.71.0`, and run `backend/proto/generate.sh` from the repository root.

[MIT license](LICENSE)
