# Azure Deployment Guide — go-search

Deploys the **full go-search stack** (React frontend, Go search engine, Python AI service, PostgreSQL with pgvector) to **Azure Container Apps** (consumption tier, scales to zero). The Go index lives on an **Azure File Share** and the embeddings in **Azure Database for PostgreSQL Flexible Server**, so both survive restarts and redeploys.

---

## Architecture

```
Internet ──HTTPS──▶ Container Apps ingress (TLS, appends X-Forwarded-For)
                      │
                      ▼
   container app "go-search"  (max 1 replica, 1 vCPU / 2 GiB in total)
   ┌──────────────────────────── one replica, shared localhost ───────────────────────────┐
   │  web  (nginx + React, :80, ingress target)                                           │
   │     /            → static frontend                                                   │
   │     /api/go/*    → 127.0.0.1:8080   (all Go routes; admin ones need the key)         │
   │     /api/ai/search → 127.0.0.1:8000                                                  │
   │  go   (REST :8080, gRPC 127.0.0.1:50051)  ── /mnt/data ──▶ Azure File Share (index/) │
   │  ai   (FastAPI :8000) ── gRPC ──▶ go     ── TLS ──▶ PostgreSQL (pgvector)             │
   │                                           ── HTTPS ─▶ Gemini embeddings API          │
   └──────────────────────────────────────────────────────────────────────────────────────┘
```

**Why one app with three containers?** Containers in one replica share `localhost`, so gRPC never leaves the replica and the browser talks to a single origin (no CORS). **Why one replica?** The index, rate limiter and job list live in process memory, and only one process may write the index on the share.

---

## Files

| File | Purpose |
|---|---|
| `azure.sh` | Deploy script. Settings at the top (override by exporting). Commands: `up`, `update`, `down` |
| `go.Dockerfile`, `python.Dockerfile`, `frontend.Dockerfile` | Images for the three containers |
| `frontend.conf.template` | nginx config; upstreams come from env (`go:8080` in Compose, `127.0.0.1:8080` on Azure) |
| `compose.yaml`, `.env.example` | Local stack with Docker Compose |

---

## What you provide

| Item | Required? | Where to get it | How to pass it |
|---|---|---|---|
| Azure login | Yes | Azure for Students subscription | `az login` |
| Docker Hub username | Yes | Free account at [hub.docker.com](https://hub.docker.com), then `docker login` | `DOCKER_USER=...` |
| Gemini API key | For AI search | [aistudio.google.com/apikey](https://aistudio.google.com/apikey) (free tier) | `GEMINI_API_KEY=...` on `up` (kept on re-runs) |
| Docker Hub read-only token | Recommended | Docker Hub → Account settings → Personal access tokens → *Read-only* | `DOCKER_HUB_TOKEN=...` on `up` (kept on re-runs) |
| Admin API key | No | Generated on first `up` and printed once | `ADMIN_API_KEY=...` to choose your own (≥16 chars) |
| Database URL | No | Created for you (Azure PostgreSQL) | `DATABASE_URL=postgresql://...` to use your own pgvector database instead |

Without a Gemini key, **Search with AI** still answers with BM25 results and a fallback notice. Without a Docker Hub token, Azure pulls the images anonymously, and Docker Hub rate limits anonymous pulls per IP, which can make a cold start fail.

---

## Prerequisites

| Tool | Check | Install |
|---|---|---|
| Azure CLI, logged in | `az group list -o none` | `curl -sL https://aka.ms/InstallAzureCLIDeb \| sudo bash`, then `az login` |
| Docker, running | `docker info` | Docker Desktop. **On WSL:** Settings → Resources → WSL integration → enable your distro |
| Docker Hub login | `docker login` | Free account at hub.docker.com |
| `jq`, `curl`, `openssl`, `git` | `jq --version` | `sudo apt install jq curl openssl git` |

> **Image visibility:** Docker Hub repositories are **public** by default. The images contain only code (no secrets, no data); secrets are set as Container Apps secrets at deploy time.

---

## Deploy

```bash
cd /path/to/go-search
DOCKER_USER=you GEMINI_API_KEY=... DOCKER_HUB_TOKEN=... ./deployement/azure.sh up
```

Different region or names:

```bash
LOCATION=southeastasia STORAGE_ACCOUNT=gosearch$RANDOM DOCKER_USER=you ./deployement/azure.sh up
```

If your subscription does not offer PostgreSQL Flexible Server in `LOCATION`, set `PG_LOCATION` to a region that does.

| Step | Action |
|---|---|
| 0 | Preflight: tools, Azure login, Docker running, valid names |
| 1 | Register `Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Storage`, `Microsoft.DBforPostgreSQL` |
| 2 | Resource group `go-search-rg` in `centralindia` |
| 3 | Storage account (HTTPS only, TLS 1.2+, no public blob access) and a 5 GiB file share |
| 4 | PostgreSQL 16 Flexible Server `<storage account>-pg`, Burstable B1ms, 32 GiB, database `gosearch`, `azure.extensions=VECTOR`. Public access limited to Azure services, TLS required. Skipped when you pass `DATABASE_URL` or the app already has one |
| 5 | Build three `linux/amd64` images and push them as `docker.io/<you>/gosearch{,-ai,-web}:<UTC time>-<git sha>` |
| 6 | Container Apps environment (creates a Log Analytics workspace for logs) |
| 7 | Register the share with the environment (refreshes the storage key on re-runs) |
| 8 | Secrets: each from the environment, else the app's **existing** secret, else new (admin key) or none (Gemini, Docker Hub) |
| 9 | PUT the full app spec, wait until provisioning succeeds and `/api/go/health` returns 200 |

At the end it prints the URL and, **only if the key is new**, the admin API key. Store it. Later you can read it with:

```bash
az containerapp secret show -n go-search -g go-search-rg --secret-name admin-api-key --query value -o tsv
```

> **Estimated time:** 15–20 minutes the first time (PostgreSQL takes 5–10), 3–5 minutes after.

---

## Verify

```bash
APP=https://$(az containerapp show -n go-search -g go-search-rg --query properties.configuration.ingress.fqdn -o tsv)
KEY=$(az containerapp secret show -n go-search -g go-search-rg --secret-name admin-api-key --query value -o tsv)

curl $APP/api/go/health

# Admin endpoints need the key — this must return 401:
curl -s -o /dev/null -w '%{http_code}\n' -X POST $APP/api/go/crawl -d '{}'

# Start a crawl
curl -X POST $APP/api/go/crawl -H "Authorization: Bearer $KEY" \
  -H 'Content-Type: application/json' \
  -d '{"url": "https://go.dev", "depth": 1, "max_pages": 20}'

# Follow it, then search both ways
curl -H "Authorization: Bearer $KEY" $APP/api/go/crawl/jobs
curl "$APP/api/go/search?q=goroutines"
curl "$APP/api/ai/search?q=goroutines"   # "fallback": false once embeddings exist
```

Then open `$APP` in a browser. The `ai` container embeds new pages every 5 minutes **while the app is awake**; after a crawl, keep the app busy (or wait for the next visit) until `fallback` turns `false`. Watch it with:

```bash
az containerapp logs show -n go-search -g go-search-rg --container ai --tail 50
```

### Persistence

The index is saved after every crawl and on `SIGTERM` (scale to zero, new revision), and loaded on startup. With `minReplicas: 0`, Azure can scale the app to zero **during** a crawl, since a crawl is not an HTTP request: what was indexed so far is saved, the rest of the crawl stops. If long crawls must finish, set `minReplicas` to 1 in `cmd_up` (costs more: the replica runs all the time). Embeddings live in PostgreSQL and are not affected.

---

## Update after a code change

```bash
DOCKER_USER=you ./deployement/azure.sh update
```

Builds and pushes all three images with a new unique tag, swaps them in one PATCH (one new revision), waits for health, and lists revisions. Secrets, infrastructure and data are left alone. Tags ending in `-dirty` were built from uncommitted changes.

To change settings or secrets (for example add a Gemini key later), re-run `up` with the new value.

---

## Teardown

```bash
./deployement/azure.sh down               # delete app + environment, KEEP index and database
./deployement/azure.sh down --everything  # delete the whole resource group, including both
```

Both ask for confirmation. The PostgreSQL server keeps billing after `down`; stop it with `az postgres flexible-server stop -g go-search-rg -n <server>` (Azure starts it again after 7 days).

---

## Cost estimate (Azure for Students)

| Resource | SKU | Est. cost |
|---|---|---|
| Container Apps | Consumption, 1 vCPU / 2 GiB while awake, scales to zero | ~$0.11 per awake hour; the first ~50 awake hours a month are free (180k vCPU-s + 360k GiB-s grant) |
| PostgreSQL Flexible Server | Burstable B1ms ($0.0286/h, eastasia) + 32 GB ($0.15/GB) | ~$25.7/month, running 24/7 whether or not anyone searches. Free if your offer includes the 12-month 750 h B1ms grant |
| Storage account + 5 GiB share | Standard LRS | ~$0.10–0.30/month |
| Log Analytics | Pay per GB ingested | Cents |
| **Total** | | **~$26/month** at light use, almost all PostgreSQL |

Prices change; check **Cost Management** in the portal after a few days. To spend nothing on the database, pass `DATABASE_URL` from a free pgvector host (for example Neon) instead.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `✖ Azure CLI is not logged in (or the login expired)` | `az login` (logins expire after 90 days without use) |
| `✖ Docker is not running` on WSL | Docker Desktop → Settings → Resources → WSL integration → enable the distro |
| `✖ Storage account name … is taken globally` | `STORAGE_ACCOUNT=gosearch$RANDOM DOCKER_USER=you ./deployement/azure.sh up` |
| PostgreSQL create fails with a region or quota error | Re-run with `PG_LOCATION=<allowed region>` (Azure for Students allows only some regions) |
| `docker push failed` | `docker login`; check `DOCKER_USER` matches your Docker Hub username |
| Provisioning `Failed` or revision never ready | `az containerapp revision list -n go-search -g go-search-rg -o table`, then logs per container: `az containerapp logs show -n go-search -g go-search-rg --container go\|ai\|web --tail 100` |
| Image pull errors (`toomanyrequests`) | Re-run `up` with `DOCKER_HUB_TOKEN=<read-only token>` |
| AI search always `fallback: true` | No Gemini key (re-run `up` with `GEMINI_API_KEY`), or embeddings not synced yet (see `ai` logs) |
| Empty index after a restart | `go` logs should say `Loaded index from /mnt/data/index`. `No saved index` means the share isn't mounted: `az containerapp env storage show -n go-search-env -g go-search-rg --storage-name gosearchfiles` |
| `permission denied` writing `/mnt/data` | The share is mounted as UID 10001; `APP_UID` at the top of `azure.sh` must match the Dockerfile user |
| Everyone gets `429` at once | `TRUST_PROXY_HEADERS` must be `true` behind the ingress, or all users share one rate-limit bucket |
