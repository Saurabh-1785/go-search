#!/usr/bin/env bash
# =============================================================================
# deployement/azure.sh — deploy the full go-search stack to Azure Container Apps.
#
#   DOCKER_USER=me ./deployement/azure.sh up         create or update everything
#                                               (safe to re-run; keeps secrets)
#   DOCKER_USER=me ./deployement/azure.sh update     code change → new images,
#                                               one new revision
#                  ./deployement/azure.sh down       delete app + environment,
#                                               KEEP index and database
#                  ./deployement/azure.sh down --everything
#                                               delete the whole resource group
#
# Optional on 'up': GEMINI_API_KEY=... (enables AI search), DATABASE_URL=...
# (use your own pgvector database instead of creating Azure PostgreSQL),
# ADMIN_API_KEY=... (else kept or generated), DOCKER_HUB_TOKEN=... (read-only
# Docker Hub token, so Azure pulls are not anonymously rate limited).
#
# Prerequisites: az (az login), docker (running, docker login), jq, curl,
#                openssl, git. The script checks them before touching Azure.
#
# Architecture:
#   resource group → storage account + file share (holds the Go index)
#                  → PostgreSQL Flexible Server (Burstable B1ms) + pgvector
#   → Container Apps environment (share registered as storage)
#   → ONE container app, 1 replica max, three containers sharing localhost:
#       web : nginx + React build, port 80, public HTTPS ingress
#             /api/go/* → 127.0.0.1:8080   /api/ai/search → 127.0.0.1:8000
#       go  : REST :8080, gRPC 127.0.0.1:50051, index on the share
#       ai  : FastAPI :8000, gRPC client → 127.0.0.1:50051, Gemini, pgvector
# =============================================================================
set -euo pipefail

# ── Settings: override any of them by exporting it first ────────────────────
#   e.g. LOCATION=westeurope STORAGE_ACCOUNT=gosearch$RANDOM DOCKER_USER=me ./deployement/azure.sh up
: "${RESOURCE_GROUP:=go-search-rg}"
: "${LOCATION:=centralindia}"            # pick a region close to your users
: "${STORAGE_ACCOUNT:=gosearchstorage}"  # GLOBAL name: 3-24 lowercase letters/digits
: "${SHARE_NAME:=go-search-data}"
: "${SHARE_QUOTA_GB:=5}"
: "${CONTAINER_APP_ENV:=go-search-env}"
: "${CONTAINER_APP_NAME:=go-search}"
: "${ENV_STORAGE_NAME:=gosearchfiles}"   # name of the share inside the environment
: "${IMAGE_REPO:=gosearch}"              # docker.io/<DOCKER_USER>/<IMAGE_REPO>[-ai|-web]:<tag>
: "${APP_UID:=10001}"                    # must match the user in go.Dockerfile
: "${PG_SERVER:=${STORAGE_ACCOUNT}-pg}"  # GLOBAL name: lowercase letters/digits/hyphens
: "${PG_LOCATION:=${LOCATION}}"          # some subscriptions only offer PostgreSQL in some regions
: "${PG_SKU:=Standard_B1ms}"
: "${PG_VERSION:=16}"
: "${PG_ADMIN:=gosearch}"
: "${PG_DB:=gosearch}"

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="./deployement/azure.sh"

# ── Output helpers ───────────────────────────────────────────────────────────
step() { printf '\n▶ %s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die()  { printf '\n✖ %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '3,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ── Preflight checks: fail early, with the fix ──────────────────────────────
require_tools() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "'$t' is not installed (needed by this script)."
  done
}

require_az_login() {
  az account show --output none 2>/dev/null \
    && az group list --query '[0].id' --output none 2>/dev/null \
    || die "Azure CLI is not logged in (or the login expired). Run: az login"
  info "Subscription: $(az account show --query '[name, id]' --output tsv | paste -sd ' ')"
}

require_docker() {
  docker info >/dev/null 2>&1 || die "Docker is not running or not reachable.
  On WSL: Docker Desktop → Settings → Resources → WSL integration → enable this distro."
}

require_docker_user() {
  [[ -n "${DOCKER_USER:-}" ]] || die "Set DOCKER_USER to your Docker Hub username, e.g. DOCKER_USER=me ${SCRIPT} ${COMMAND}"
}

# ── Images: unique tag per deploy ────────────────────────────────────────────
# <UTC timestamp>-<git sha>[-dirty]. A new tag on every deploy is what makes
# Azure create a new revision: re-pushing ':latest' and "updating" to the same
# image string does nothing.
image_tag() {
  local sha
  sha="$(git -C "$PROJECT_ROOT" rev-parse --short HEAD 2>/dev/null || echo nogit)"
  if [[ -n "$(git -C "$PROJECT_ROOT" status --porcelain 2>/dev/null)" ]]; then
    sha="${sha}-dirty"
  fi
  printf '%s-%s' "$(date -u +%Y%m%d%H%M%S)" "$sha"
}

# build_one <image> <dockerfile> <context>
build_one() {
  info "Building $1"
  docker build --platform linux/amd64 -t "$1" -f "$2" "$3"
  docker push "$1" || die "docker push failed. Run 'docker login' and check the repository name."
}

# build_images sets IMAGE_GO, IMAGE_AI and IMAGE_WEB.
build_images() {
  local tag base="docker.io/${DOCKER_USER}/${IMAGE_REPO}"
  tag="$(image_tag)"
  IMAGE_GO="${base}:${tag}"
  IMAGE_AI="${base}-ai:${tag}"
  IMAGE_WEB="${base}-web:${tag}"
  build_one "$IMAGE_GO"  "$PROJECT_ROOT/deployement/go.Dockerfile"       "$PROJECT_ROOT/backend/go-backend"
  build_one "$IMAGE_AI"  "$PROJECT_ROOT/deployement/python.Dockerfile"   "$PROJECT_ROOT/backend/python-backend"
  build_one "$IMAGE_WEB" "$PROJECT_ROOT/deployement/frontend.Dockerfile" "$PROJECT_ROOT"
}

# ── Container app helpers ────────────────────────────────────────────────────
app_exists() {
  az containerapp show -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" --output none 2>/dev/null
}

env_exists() {
  az containerapp env show -n "$CONTAINER_APP_ENV" -g "$RESOURCE_GROUP" --output none 2>/dev/null
}

# Recent az versions create "Express" environments by default, and Express
# cannot mount Azure Files. The mode is only visible in newer API versions.
env_url() {
  printf 'https://management.azure.com/subscriptions/%s/resourceGroups/%s/providers/Microsoft.App/managedEnvironments/%s?api-version=2025-10-02-preview' \
    "$(az account show --query id --output tsv)" "$RESOURCE_GROUP" "$CONTAINER_APP_ENV"
}

env_mode() {
  az rest --method GET --url "$(env_url)" --query properties.environmentMode --output tsv
}

# create_env: Log Analytics workspace for logs (small cost per GB), then an
# ARM PUT of a WorkloadProfiles environment with only the Consumption profile
# (scales to zero, pay per use, supports Azure Files).
create_env() {
  local workspace="${CONTAINER_APP_ENV}-logs" customer_id shared_key body state i
  az monitor log-analytics workspace create -g "$RESOURCE_GROUP" -n "$workspace" -l "$LOCATION" --output none
  customer_id="$(az monitor log-analytics workspace show -g "$RESOURCE_GROUP" -n "$workspace" \
    --query customerId --output tsv)"
  shared_key="$(az monitor log-analytics workspace get-shared-keys -g "$RESOURCE_GROUP" -n "$workspace" \
    --query primarySharedKey --output tsv)"
  body="$(jq -n --arg location "$LOCATION" --arg cid "$customer_id" --arg key "$shared_key" '{
    location: $location,
    properties: {
      environmentMode: "WorkloadProfiles",
      workloadProfiles: [ { name: "Consumption", workloadProfileType: "Consumption" } ],
      appLogsConfiguration: { destination: "log-analytics",
        logAnalyticsConfiguration: { customerId: $cid, sharedKey: $key } }
    }}')"
  unset shared_key
  az rest --method PUT --url "$(env_url)" --headers "Content-Type=application/json" \
    --body "$body" --output none
  unset body
  for i in $(seq 1 60); do
    state="$(az rest --method GET --url "$(env_url)" --query properties.provisioningState --output tsv 2>/dev/null || true)"
    case "$state" in
      Succeeded) return 0 ;;
      Failed|Canceled) die "Environment provisioning ${state}." ;;
    esac
    info "Environment: ${state:-pending}... (${i}/60)"
    sleep 10
  done
  die "Timed out waiting for the environment."
}

# app_secret <name> prints a secret of the existing app, or fails.
app_secret() {
  local value
  value="$(az containerapp secret show -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" \
    --secret-name "$1" --query value --output tsv 2>/dev/null)" && [[ -n "$value" ]] \
    && printf '%s' "$value"
}

app_fqdn() {
  az containerapp show -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" \
    --query properties.configuration.ingress.fqdn --output tsv
}

app_url() {
  printf 'https://management.azure.com/subscriptions/%s/resourceGroups/%s/providers/Microsoft.App/containerApps/%s?api-version=2024-03-01' \
    "$(az account show --query id --output tsv)" "$RESOURCE_GROUP" "$CONTAINER_APP_NAME"
}

wait_provisioned() {
  local state i
  for i in $(seq 1 60); do
    state="$(az containerapp show -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" \
      --query properties.provisioningState --output tsv 2>/dev/null || true)"
    case "$state" in
      Succeeded) info "Provisioning: Succeeded"; return 0 ;;
      Failed|Canceled) die "Provisioning ${state}. Inspect with:
  az containerapp revision list -n ${CONTAINER_APP_NAME} -g ${RESOURCE_GROUP} -o table" ;;
    esac
    info "Provisioning: ${state:-pending}... (${i}/60)"
    sleep 5
  done
  die "Timed out waiting for provisioning."
}

# wait_healthy polls the Go health route through the web container until it
# returns 200. With minReplicas 0 the first request triggers a cold start.
wait_healthy() {
  local url="https://$1/api/go/health" i
  for i in $(seq 1 48); do
    if curl -fsS --max-time 10 "$url" >/dev/null 2>&1; then
      info "Health check OK: ${url}"
      return 0
    fi
    info "Waiting for ${url} ... (${i}/48)"
    sleep 5
  done
  die "App did not become healthy. Logs (container go, ai or web):
  az containerapp logs show -n ${CONTAINER_APP_NAME} -g ${RESOURCE_GROUP} --container go --tail 100"
}

# ── Database: DATABASE_URL from env > existing app secret > Azure PostgreSQL ─
setup_database() {
  if [[ -n "${DATABASE_URL:-}" ]]; then
    info "Using DATABASE_URL from the environment (no Azure PostgreSQL created)"
    return 0
  fi
  if app_exists && DATABASE_URL="$(app_secret database-url)"; then
    info "Keeping the existing database-url secret"
    return 0
  fi

  [[ "$PG_SERVER" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] \
    || die "PG_SERVER must be 3-63 lowercase letters, digits or hyphens (got '${PG_SERVER}')."
  # Upper, lower, digit and symbol: meets Azure's complexity rule, URL-safe.
  local password host
  password="Gs-$(openssl rand -hex 20)"
  if az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" --output none 2>/dev/null; then
    info "Server ${PG_SERVER} exists but no stored connection string: resetting its admin password"
    az postgres flexible-server update -g "$RESOURCE_GROUP" -n "$PG_SERVER" \
      --admin-password "$password" --output none
  else
    info "Creating PostgreSQL ${PG_VERSION} server ${PG_SERVER} (${PG_SKU}, ${PG_LOCATION}); takes 5-10 minutes"
    # --public-access 0.0.0.0 admits Azure services only (Container Apps has
    # no fixed outbound IP on the consumption plan). TLS is required.
    az postgres flexible-server create -g "$RESOURCE_GROUP" -n "$PG_SERVER" -l "$PG_LOCATION" \
      --tier Burstable --sku-name "$PG_SKU" --storage-size 32 --version "$PG_VERSION" \
      --admin-user "$PG_ADMIN" --admin-password "$password" \
      --public-access 0.0.0.0 --yes --output none
  fi
  # Separate step: recent az versions accept --database-name on create only
  # for elastic clusters.
  if az postgres flexible-server db show -g "$RESOURCE_GROUP" -s "$PG_SERVER" -n "$PG_DB" --output none 2>/dev/null; then
    info "Database ${PG_DB} exists — reusing it"
  else
    az postgres flexible-server db create -g "$RESOURCE_GROUP" -s "$PG_SERVER" -n "$PG_DB" --output none
    info "Created database ${PG_DB}"
  fi
  # pgvector must be allow-listed before CREATE EXTENSION (done by the ai service).
  az postgres flexible-server parameter set -g "$RESOURCE_GROUP" -s "$PG_SERVER" \
    -n azure.extensions -v VECTOR --output none
  host="$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" \
    --query fullyQualifiedDomainName --output tsv)"
  DATABASE_URL="postgresql://${PG_ADMIN}:${password}@${host}:5432/${PG_DB}?sslmode=require"
  unset password
  info "Database ready: ${host}"
}

# =============================================================================
# up — create or update the whole stack (idempotent)
# =============================================================================
cmd_up() {
  step "[0/9] Preflight checks"
  require_tools az docker jq curl openssl git
  require_docker_user
  require_az_login
  require_docker
  [[ "$STORAGE_ACCOUNT" =~ ^[a-z0-9]{3,24}$ ]] \
    || die "STORAGE_ACCOUNT must be 3-24 lowercase letters/digits (got '${STORAGE_ACCOUNT}')."
  [[ -z "${ADMIN_API_KEY:-}" || ${#ADMIN_API_KEY} -ge 16 ]] \
    || die "ADMIN_API_KEY must be at least 16 characters."

  # 1. Resource providers: one-time per subscription, no-op afterwards.
  step "[1/9] Registering resource providers"
  local ns
  for ns in Microsoft.App Microsoft.OperationalInsights Microsoft.Storage Microsoft.DBforPostgreSQL; do
    az provider register --namespace "$ns" --wait --output none
    info "$ns registered"
  done

  step "[2/9] Resource group ${RESOURCE_GROUP} (${LOCATION})"
  az group create --name "$RESOURCE_GROUP" --location "$LOCATION" --output none

  # 3. Storage: holds the index across restarts and redeploys.
  step "[3/9] Storage account ${STORAGE_ACCOUNT} and share ${SHARE_NAME}"
  if az storage account show -n "$STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" --output none 2>/dev/null; then
    info "Storage account exists — reusing it (existing index data is kept)"
    az storage account update -n "$STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" \
      --https-only true --min-tls-version TLS1_2 --allow-blob-public-access false \
      --output none
  else
    local available
    available="$(az storage account check-name --name "$STORAGE_ACCOUNT" --query nameAvailable --output tsv)"
    [[ "$available" == "true" ]] || die "Storage account name '${STORAGE_ACCOUNT}' is taken globally.
  Pick another: STORAGE_ACCOUNT=gosearch\$RANDOM DOCKER_USER=${DOCKER_USER} ${SCRIPT} up"
    # Hardened defaults: HTTPS only, TLS 1.2+, no anonymous blob access.
    az storage account create -n "$STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" -l "$LOCATION" \
      --sku Standard_LRS --kind StorageV2 \
      --https-only true --min-tls-version TLS1_2 --allow-blob-public-access false \
      --output none
    info "Created storage account"
  fi
  # share-rm goes through Azure Resource Manager, so no storage key is needed here.
  if [[ "$(az storage share-rm exists -g "$RESOURCE_GROUP" --storage-account "$STORAGE_ACCOUNT" \
          -n "$SHARE_NAME" --query exists --output tsv)" == "true" ]]; then
    info "File share exists — reusing it"
  else
    az storage share-rm create -g "$RESOURCE_GROUP" --storage-account "$STORAGE_ACCOUNT" \
      -n "$SHARE_NAME" --quota "$SHARE_QUOTA_GB" --output none
    info "Created file share (${SHARE_QUOTA_GB} GiB)"
  fi

  step "[4/9] PostgreSQL with pgvector"
  setup_database

  step "[5/9] Container images (go, ai, web)"
  build_images

  step "[6/9] Container Apps environment ${CONTAINER_APP_ENV}"
  if env_exists; then
    [[ "$(env_mode)" != "Express" ]] || die "Environment ${CONTAINER_APP_ENV} is in Express mode, which cannot mount file shares.
  Delete it, then re-run up:  az containerapp env delete -n ${CONTAINER_APP_ENV} -g ${RESOURCE_GROUP} --yes"
    info "Environment exists — reusing it"
  else
    create_env
    info "Created environment (WorkloadProfiles mode, Consumption profile)"
  fi

  # 7. 'storage set' is an upsert: re-running refreshes the account key. The
  #    key goes into a variable and straight to az, never to the output.
  step "[7/9] Attaching file share to the environment as '${ENV_STORAGE_NAME}'"
  local storage_key
  storage_key="$(az storage account keys list -n "$STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" \
    --query '[0].value' --output tsv)"
  az containerapp env storage set -n "$CONTAINER_APP_ENV" -g "$RESOURCE_GROUP" \
    --storage-name "$ENV_STORAGE_NAME" \
    --azure-file-account-name "$STORAGE_ACCOUNT" \
    --azure-file-account-key "$storage_key" \
    --azure-file-share-name "$SHARE_NAME" \
    --access-mode ReadWrite --output none
  unset storage_key

  # 8. Secrets. Priority for each: environment > existing app secret > new/none.
  step "[8/9] Secrets"
  local key_is_new=false
  if [[ -n "${ADMIN_API_KEY:-}" ]]; then
    info "Admin key: from the environment"
  elif app_exists && ADMIN_API_KEY="$(app_secret admin-api-key)"; then
    info "Admin key: keeping the existing secret"
  else
    ADMIN_API_KEY="$(openssl rand -hex 32)"
    key_is_new=true
    info "Admin key: generated a new one"
  fi
  if [[ -n "${GEMINI_API_KEY:-}" ]]; then
    info "Gemini key: from the environment"
  elif app_exists && GEMINI_API_KEY="$(app_secret gemini-api-key)"; then
    info "Gemini key: keeping the existing secret"
  else
    GEMINI_API_KEY=""
    info "Gemini key: none. 'Search with AI' returns BM25 results with a fallback notice."
    info "            Re-run with GEMINI_API_KEY=... to enable semantic search."
  fi
  if [[ -n "${DOCKER_HUB_TOKEN:-}" ]]; then
    info "Docker Hub pull token: from the environment"
  elif app_exists && DOCKER_HUB_TOKEN="$(app_secret docker-hub-token)"; then
    info "Docker Hub pull token: keeping the existing secret"
  else
    DOCKER_HUB_TOKEN=""
    info "Docker Hub pull token: none (anonymous pulls are rate limited per IP)"
  fi

  # 9. ARM PUT of the full desired state. Why not 'az containerapp create':
  #    it cannot declare volumes, and its --yaml input has had parsing bugs.
  #    A PUT is idempotent: same input, same result.
  #    maxReplicas 1 on purpose: the index, rate limiter and job list live in
  #    process memory, and only one process may write the index on the share.
  #    Container CPU/memory must sum to a valid pair: 0.5+0.25+0.25 = 1.0 / 2Gi.
  step "[9/9] Deploying container app ${CONTAINER_APP_NAME}"
  local env_id body_file
  env_id="$(az containerapp env show -n "$CONTAINER_APP_ENV" -g "$RESOURCE_GROUP" --query id --output tsv)"

  # The body holds secrets: mktemp creates it with mode 0600 and the trap
  # removes it however the script exits. jq escapes every value.
  body_file="$(mktemp "${TMPDIR:-/tmp}/go-search-app-XXXXXX.json")"
  # shellcheck disable=SC2064  # expand now: body_file is local to this function
  trap "rm -f '$body_file'" EXIT

  jq -n \
    --arg location "$LOCATION" \
    --arg envId "$env_id" \
    --arg imageGo "$IMAGE_GO" \
    --arg imageAi "$IMAGE_AI" \
    --arg imageWeb "$IMAGE_WEB" \
    --arg key "$ADMIN_API_KEY" \
    --arg db "$DATABASE_URL" \
    --arg gemini "$GEMINI_API_KEY" \
    --arg dockerUser "$DOCKER_USER" \
    --arg dockerToken "$DOCKER_HUB_TOKEN" \
    --arg storageName "$ENV_STORAGE_NAME" \
    --arg mountOptions "uid=${APP_UID},gid=${APP_UID},dir_mode=0750,file_mode=0640" \
    '($gemini != "") as $hasGemini | ($dockerToken != "") as $hasToken |
    {
      location: $location,
      properties: {
        managedEnvironmentId: $envId,
        workloadProfileName: "Consumption",
        configuration: {
          activeRevisionsMode: "Single",
          ingress: { external: true, targetPort: 80, transport: "auto", allowInsecure: false },
          secrets: (
            [ { name: "admin-api-key", value: $key },
              { name: "database-url",  value: $db } ]
            + (if $hasGemini then [ { name: "gemini-api-key",   value: $gemini } ] else [] end)
            + (if $hasToken  then [ { name: "docker-hub-token", value: $dockerToken } ] else [] end)
          ),
          registries: (if $hasToken then
            [ { server: "docker.io", username: $dockerUser, passwordSecretRef: "docker-hub-token" } ]
            else [] end)
        },
        template: {
          scale: { minReplicas: 0, maxReplicas: 1 },
          volumes: [ {
            name: "index-data", storageType: "AzureFile", storageName: $storageName,
            mountOptions: $mountOptions
          } ],
          containers: [
            {
              name: "web",
              image: $imageWeb,
              resources: { cpu: 0.25, memory: "0.5Gi" },
              env: [
                { name: "GO_UPSTREAM", value: "127.0.0.1:8080" },
                { name: "AI_UPSTREAM", value: "127.0.0.1:8000" }
              ],
              probes: [
                { type: "Startup",  tcpSocket: { port: 80 }, periodSeconds: 3, failureThreshold: 20 },
                { type: "Liveness", tcpSocket: { port: 80 }, periodSeconds: 30, failureThreshold: 3 }
              ]
            },
            {
              name: "go",
              image: $imageGo,
              resources: { cpu: 0.5, memory: "1Gi" },
              env: [
                { name: "DATA_DIR",            value: "/mnt/data" },
                { name: "PORT",                value: "8080" },
                { name: "GRPC_ADDR",           value: "127.0.0.1:50051" },
                { name: "TRUST_PROXY_HEADERS", value: "true" },
                { name: "ADMIN_API_KEY",       secretRef: "admin-api-key" }
              ],
              volumeMounts: [ { volumeName: "index-data", mountPath: "/mnt/data" } ],
              probes: [
                { type: "Startup",  httpGet: { path: "/health", port: 8080 },
                  initialDelaySeconds: 2, periodSeconds: 3, failureThreshold: 40 },
                { type: "Liveness", httpGet: { path: "/health", port: 8080 },
                  periodSeconds: 30, failureThreshold: 3 }
              ]
            },
            {
              name: "ai",
              image: $imageAi,
              resources: { cpu: 0.25, memory: "0.5Gi" },
              env: (
                [ { name: "GO_GRPC_TARGET",        value: "127.0.0.1:50051" },
                  { name: "DATABASE_URL",          secretRef: "database-url" },
                  { name: "SYNC_INTERVAL_SECONDS", value: "300" } ]
                + (if $hasGemini then [ { name: "GEMINI_API_KEY", secretRef: "gemini-api-key" } ] else [] end)
              ),
              probes: [
                { type: "Startup",  tcpSocket: { port: 8000 }, periodSeconds: 3, failureThreshold: 40 },
                { type: "Liveness", tcpSocket: { port: 8000 }, periodSeconds: 30, failureThreshold: 3 }
              ]
            }
          ]
        }
      }
    }' > "$body_file"

  az rest --method PUT --url "$(app_url)" \
    --headers "Content-Type=application/json" \
    --body "@${body_file}" \
    --output none
  rm -f "$body_file"

  wait_provisioned
  local fqdn
  fqdn="$(app_fqdn)"
  wait_healthy "$fqdn"

  cat <<EOF

════════════════════════════════════════════════════════════
  ✅  go-search is live
  App      : https://${fqdn}
  Go API   : https://${fqdn}/api/go/search?q=golang
  AI API   : https://${fqdn}/api/ai/search?q=golang
  Images   : ${IMAGE_GO}
             ${IMAGE_AI}
             ${IMAGE_WEB}
  Index    : ${STORAGE_ACCOUNT} → file share ${SHARE_NAME} → index/
EOF
  if [[ "$key_is_new" == true ]]; then
    cat <<EOF

  Admin API key (new — store it now; re-runs keep it):
    ${ADMIN_API_KEY}
EOF
  else
    cat <<EOF

  Admin API key unchanged. To view it:
    az containerapp secret show -n ${CONTAINER_APP_NAME} -g ${RESOURCE_GROUP} --secret-name admin-api-key --query value -o tsv
EOF
  fi
  cat <<EOF

  Index pages:  curl -X POST https://${fqdn}/api/go/crawl \\
                  -H "Authorization: Bearer \$ADMIN_API_KEY" \\
                  -d '{"url":"https://go.dev","max_pages":20}'
  The ai container embeds new pages within SYNC_INTERVAL_SECONDS (300) while the app is awake.
════════════════════════════════════════════════════════════
EOF
}

# =============================================================================
# update — new images, one new revision; infrastructure, secrets, data untouched
# =============================================================================
cmd_update() {
  step "Preflight checks"
  require_tools az docker jq curl git
  require_docker_user
  require_az_login
  require_docker
  app_exists || die "Container app '${CONTAINER_APP_NAME}' not found in '${RESOURCE_GROUP}'.
  Create it first: DOCKER_USER=${DOCKER_USER} ${SCRIPT} up"

  build_images

  # PATCH the template only (no secrets in the body). Swapping all three
  # images in one request yields one revision instead of three.
  step "Rolling out new images"
  local body fqdn
  body="$(az rest --method GET --url "$(app_url)" | jq \
    --arg go "$IMAGE_GO" --arg ai "$IMAGE_AI" --arg web "$IMAGE_WEB" '
    {properties: {template: (.properties.template | .containers |= map(
      .image = ({go: $go, ai: $ai, web: $web}[.name] // .image)))}}')"
  az rest --method PATCH --url "$(app_url)" \
    --headers "Content-Type=application/json" --body "$body" --output none

  wait_provisioned
  fqdn="$(app_fqdn)"
  wait_healthy "$fqdn"

  step "Revisions"
  az containerapp revision list -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" \
    --query "[].{revision:name, active:properties.active, created:properties.createdTime}" \
    --output table

  printf '\n✅ Deployed to https://%s\n' "$fqdn"
}

# =============================================================================
# down — delete the app (keep index and database), or everything
# =============================================================================
cmd_down() {
  local mode="app" answer
  case "${1:-}" in
    "") ;;
    --everything) mode="everything" ;;
    *) die "Unknown option '$1'. Use: ${SCRIPT} down [--everything]" ;;
  esac

  require_tools az
  require_az_login

  if [[ "$mode" == "everything" ]]; then
    printf '\nThis PERMANENTLY deletes resource group %s, including the index in %s\n' \
      "$RESOURCE_GROUP" "$STORAGE_ACCOUNT"
    printf 'and the PostgreSQL server %s with all embeddings.\n' "$PG_SERVER"
    read -r -p "Type the resource group name to confirm: " answer
    [[ "$answer" == "$RESOURCE_GROUP" ]] || die "Not confirmed. Nothing deleted."
    az group delete -n "$RESOURCE_GROUP" --yes --no-wait
    info "Deletion started (runs in the background on Azure)."
    return 0
  fi

  printf '\nThis deletes container app %s and environment %s.\n' "$CONTAINER_APP_NAME" "$CONTAINER_APP_ENV"
  printf 'Storage account %s (the index) and PostgreSQL server %s are kept.\n' "$STORAGE_ACCOUNT" "$PG_SERVER"
  read -r -p "Continue? [y/N] " answer
  [[ "$answer" =~ ^[Yy]$ ]] || die "Not confirmed. Nothing deleted."

  if app_exists; then
    az containerapp delete -n "$CONTAINER_APP_NAME" -g "$RESOURCE_GROUP" --yes --output none
    info "Deleted container app"
  else
    info "Container app not found — skipping"
  fi
  if env_exists; then
    az containerapp env delete -n "$CONTAINER_APP_ENV" -g "$RESOURCE_GROUP" --yes --output none
    info "Deleted environment"
  else
    info "Environment not found — skipping"
  fi
  info "The PostgreSQL server still bills while running. To pause compute (Azure restarts it after 7 days):"
  info "  az postgres flexible-server stop -g ${RESOURCE_GROUP} -n ${PG_SERVER}"
  info "Recreate the app any time with: DOCKER_USER=<you> ${SCRIPT} up"
}

# ── Dispatch ─────────────────────────────────────────────────────────────────
COMMAND="${1:-}"
shift || true
case "$COMMAND" in
  up)              cmd_up ;;
  update)          cmd_update ;;
  down)            cmd_down "$@" ;;
  ""|-h|--help|help) usage ;;
  *) usage >&2; die "Unknown command '${COMMAND}'." ;;
esac
