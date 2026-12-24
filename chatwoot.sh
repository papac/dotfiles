#!/usr/bin/env bash
# Deploy Chatwoot CE (chatwoot/chatwoot:v4.21.0-ce) with plain Docker:
# Postgres (pgvector) + Redis + Rails web + Sidekiq on a private network.
# Safe to re-run: secrets are kept in $DATA_DIR/chatwoot.env, the database and
# uploads live in named volumes, and only the web/worker containers are replaced.
#
# Usage:
#   FRONTEND_URL=https://chat.example.com ./deploy-chatwoot.sh
set -euo pipefail

CHATWOOT_IMAGE="chatwoot/chatwoot:${CHATWOOT_VERSION:-v4.21.0-ce}"
POSTGRES_IMAGE="${POSTGRES_IMAGE:-pgvector/pgvector:pg16}"
REDIS_IMAGE="${REDIS_IMAGE:-redis:7-alpine}"

FRONTEND_URL="${FRONTEND_URL:-http://localhost:3000}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"   # keep on loopback behind a reverse proxy; 0.0.0.0 to expose
HOST_PORT="${HOST_PORT:-3000}"
DATA_DIR="${DATA_DIR:-/opt/chatwoot}"
PREFIX="${PREFIX:-chatwoot}"

NET="${PREFIX}-net"
PG="${PREFIX}-postgres"
REDIS="${PREFIX}-redis"
WEB="${PREFIX}-web"
WORKER="${PREFIX}-sidekiq"
ENV_FILE="${DATA_DIR}/chatwoot.env"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

command -v docker >/dev/null || die "docker is not installed"
command -v openssl >/dev/null || die "openssl is required to generate secrets"
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon"

# --- 1. Secrets (generated once, then reused) -------------------------------
mkdir -p "$DATA_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  log "Generating secrets in $ENV_FILE"
  umask 077
  cat >"$ENV_FILE" <<EOF
SECRET_KEY_BASE=$(openssl rand -hex 64)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
REDIS_PASSWORD=$(openssl rand -hex 24)
EOF
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

# Env shared by the web, worker and migration containers.
APP_ENV=(
  -e RAILS_ENV=production
  -e NODE_ENV=production
  -e INSTALLATION_ENV=docker
  -e RAILS_LOG_TO_STDOUT=true
  -e LOG_LEVEL=info
  -e FRONTEND_URL="$FRONTEND_URL"
  -e SECRET_KEY_BASE="$SECRET_KEY_BASE"
  -e POSTGRES_HOST="$PG"
  -e POSTGRES_PORT=5432
  -e POSTGRES_DATABASE=chatwoot
  -e POSTGRES_USERNAME=chatwoot
  -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD"
  -e REDIS_URL="redis://${REDIS}:6379"
  -e REDIS_PASSWORD="$REDIS_PASSWORD"
  -e ACTIVE_STORAGE_SERVICE=local
  -e ENABLE_ACCOUNT_SIGNUP=false
)
# Optional SMTP: export these before running to enable outgoing mail.
for v in MAILER_SENDER_EMAIL SMTP_ADDRESS SMTP_PORT SMTP_USERNAME SMTP_PASSWORD \
         SMTP_AUTHENTICATION SMTP_ENABLE_STARTTLS_AUTO SMTP_DOMAIN; do
  if [[ -n "${!v:-}" ]]; then APP_ENV+=(-e "$v=${!v}"); fi
done

# --- 2. Images, network, volumes --------------------------------------------
log "Pulling images"
docker pull "$CHATWOOT_IMAGE"
docker pull "$POSTGRES_IMAGE"
docker pull "$REDIS_IMAGE"

docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
for vol in "${PREFIX}-pgdata" "${PREFIX}-redisdata" "${PREFIX}-storage"; do
  docker volume inspect "$vol" >/dev/null 2>&1 || docker volume create "$vol" >/dev/null
done

running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }

# --- 3. Postgres and Redis (left alone if already running) -------------------
if ! running "$PG"; then
  docker rm -f "$PG" >/dev/null 2>&1 || true
  log "Starting Postgres"
  docker run -d --name "$PG" --network "$NET" --restart unless-stopped \
    -e POSTGRES_DB=chatwoot \
    -e POSTGRES_USER=chatwoot \
    -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
    -v "${PREFIX}-pgdata:/var/lib/postgresql/data" \
    "$POSTGRES_IMAGE" >/dev/null
fi

if ! running "$REDIS"; then
  docker rm -f "$REDIS" >/dev/null 2>&1 || true
  log "Starting Redis"
  docker run -d --name "$REDIS" --network "$NET" --restart unless-stopped \
    -v "${PREFIX}-redisdata:/data" \
    "$REDIS_IMAGE" redis-server --appendonly yes --requirepass "$REDIS_PASSWORD" >/dev/null
fi

log "Waiting for Postgres"
for i in $(seq 1 60); do
  docker exec "$PG" pg_isready -U chatwoot -d chatwoot >/dev/null 2>&1 && break
  [[ $i -eq 60 ]] && die "Postgres did not become ready (docker logs $PG)"
  sleep 2
done

# --- 4. Database prepare (create on first run, migrate on upgrade) ----------
log "Preparing the database (db:chatwoot_prepare)"
docker run --rm --network "$NET" "${APP_ENV[@]}" \
  -v "${PREFIX}-storage:/app/storage" \
  --entrypoint docker/entrypoints/rails.sh \
  "$CHATWOOT_IMAGE" bundle exec rails db:chatwoot_prepare

# --- 5. Web and Sidekiq (replaced on every run) ------------------------------
docker rm -f "$WEB" "$WORKER" >/dev/null 2>&1 || true

log "Starting Rails web on ${BIND_ADDR}:${HOST_PORT}"
docker run -d --name "$WEB" --network "$NET" --restart unless-stopped \
  "${APP_ENV[@]}" \
  -v "${PREFIX}-storage:/app/storage" \
  -p "${BIND_ADDR}:${HOST_PORT}:3000" \
  --entrypoint docker/entrypoints/rails.sh \
  "$CHATWOOT_IMAGE" bundle exec rails s -p 3000 -b 0.0.0.0 >/dev/null

log "Starting Sidekiq"
docker run -d --name "$WORKER" --network "$NET" --restart unless-stopped \
  "${APP_ENV[@]}" \
  -v "${PREFIX}-storage:/app/storage" \
  "$CHATWOOT_IMAGE" bundle exec sidekiq -C config/sidekiq.yml >/dev/null

# --- 6. Health check ---------------------------------------------------------
log "Waiting for Chatwoot to answer"
for _ in $(seq 1 60); do
  if docker exec "$WEB" wget -qO- http://127.0.0.1:3000/api >/dev/null 2>&1; then
    log "Chatwoot ${CHATWOOT_IMAGE##*:} is up: ${FRONTEND_URL}"
    log "Open it and create the first admin account."
    exit 0
  fi
  sleep 3
done
docker logs --tail 50 "$WEB" >&2
die "Chatwoot did not answer on /api after 3 minutes"
