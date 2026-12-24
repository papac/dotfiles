#!/usr/bin/env bash
# Deploy or upgrade Chatwoot CE (chatwoot/chatwoot:v4.21.0-ce) with plain Docker:
# Postgres (pgvector) + Redis + Rails web + Sidekiq on a private network,
# behind a Caddy reverse proxy that gets the TLS certificate automatically.
# Safe to re-run: secrets are kept in $DATA_DIR/chatwoot.env, the database,
# uploads and certificates live in named volumes, and only the web, worker and
# Caddy containers are replaced.
#
# Installs Docker Engine first when it is missing (Debian, Ubuntu, Fedora,
# RHEL, CentOS, Rocky, Alma), re-running itself under sudo when needed.
#
# Usage (DNS A/AAAA record of the domain must already point at this host,
# ports 80 and 443 open):
#   FRONTEND_URL=https://chat.example.com ACME_EMAIL=ops@example.com ./deploy-chatwoot.sh
# Caddy modes:
#   CADDY=1    (default) Caddy in a Docker container, config in $DATA_DIR/Caddyfile
#   CADDY=host Caddy installed on the server as a systemd service (installed if
#              missing), site in /etc/caddy/sites/chatwoot.caddy
#   CADDY=0    no proxy: point your own at 127.0.0.1:3000
set -Eeuo pipefail

CHATWOOT_IMAGE="chatwoot/chatwoot:${CHATWOOT_VERSION:-v4.21.0-ce}"
POSTGRES_IMAGE="${POSTGRES_IMAGE:-pgvector/pgvector:pg16}"
REDIS_IMAGE="${REDIS_IMAGE:-redis:7-alpine}"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2-alpine}"

FRONTEND_URL="${FRONTEND_URL:-}"
CADDY="${CADDY:-1}"                   # 1 = Caddy container, host = Caddy service on the server, 0 = none
ACME_EMAIL="${ACME_EMAIL:-}"          # optional, for Let's Encrypt expiry notices
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"   # Rails stays on loopback; Caddy reaches it over the Docker network
HOST_PORT="${HOST_PORT:-3000}"
DATA_DIR="${DATA_DIR:-/opt/chatwoot}"
PREFIX="${PREFIX:-chatwoot}"

NET="${PREFIX}-net"
PG="${PREFIX}-postgres"
REDIS="${PREFIX}-redis"
WEB="${PREFIX}-web"
WORKER="${PREFIX}-sidekiq"
PROXY="${PREFIX}-caddy"
ENV_FILE="${DATA_DIR}/chatwoot.env"
CADDYFILE="${DATA_DIR}/Caddyfile"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
# Say where a failing command stopped the script instead of exiting silently.
on_err() {
  local rc=$? line=$1 cmd=$2
  printf '\033[1;31mERROR:\033[0m line %s exited %s: %s\n' "$line" "$rc" "$cmd" >&2
  exit "$rc"
}
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

[[ "$(uname -s)" == "Linux" ]] || die "this script targets a Linux server (on macOS use Docker Desktop)"

[[ "$FRONTEND_URL" == https://* ]] || die "set FRONTEND_URL=https://your.domain (Caddy serves it over TLS)"
DOMAIN="${FRONTEND_URL#https://}"
DOMAIN="${DOMAIN%%/*}"
[[ -n "$DOMAIN" ]] || die "cannot read a domain from FRONTEND_URL=$FRONTEND_URL"
case "$CADDY" in 1|host|0) ;; *) die "CADDY must be 1, host or 0 (got '$CADDY')" ;; esac

# Root is needed to install packages, write $DATA_DIR and talk to the daemon.
# -E keeps FRONTEND_URL, ACME_EMAIL, SMTP_* … across sudo.
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null || die "run as root (sudo is not installed)"
  exec sudo -E bash "$0" "$@"
fi

# --- 0. Docker Engine from Docker's own repository (only if missing) --------
install_docker() {
  [[ -r /etc/os-release ]] || die "cannot detect the distribution; install Docker by hand: https://docs.docker.com/engine/install/"
  # shellcheck disable=SC1091
  . /etc/os-release
  local distro="$ID" codename="${VERSION_CODENAME:-}"
  # Ubuntu derivatives (Mint, Pop!_OS…) use Ubuntu's repository.
  if [[ "$distro" != ubuntu && "$distro" != debian && "${ID_LIKE:-}" == *ubuntu* ]]; then
    distro=ubuntu
    codename="${UBUNTU_CODENAME:-$codename}"
  fi

  log "Installing Docker Engine on ${PRETTY_NAME:-$ID}"
  case "$distro" in
    ubuntu|debian)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y ca-certificates curl openssl
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${distro} ${codename} stable" \
        >/etc/apt/sources.list.d/docker.list
      apt-get update -y
      apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      ;;
    fedora|rhel|centos|rocky|almalinux)
      local repo="centos"
      [[ "$distro" == fedora ]] && repo="fedora"
      [[ "$distro" == rhel ]] && repo="rhel"
      dnf -y install dnf-plugins-core openssl
      # dnf5 (Fedora 41+) and dnf4 spell "add a repo" differently.
      dnf config-manager addrepo --from-repofile="https://download.docker.com/linux/${repo}/docker-ce.repo" 2>/dev/null \
        || dnf config-manager --add-repo "https://download.docker.com/linux/${repo}/docker-ce.repo"
      dnf -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      ;;
    *)
      die "unsupported distribution '$ID'; install Docker by hand: https://docs.docker.com/engine/install/"
      ;;
  esac
}

if ! command -v docker >/dev/null; then
  install_docker
fi
if ! docker info >/dev/null 2>&1; then
  log "Starting the Docker daemon"
  systemctl enable --now docker
  for _ in $(seq 1 20); do docker info >/dev/null 2>&1 && break; sleep 1; done
fi
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (systemctl status docker)"
log "Docker $(docker version --format '{{.Server.Version}}') ready"

command -v openssl >/dev/null || die "openssl is required to generate secrets"

# --- 1. Secrets (generated once, then reused) -------------------------------
mkdir -p "$DATA_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  log "Generating secrets in $ENV_FILE"
  (umask 077 && : >"$ENV_FILE")
fi
# Adds a key only when it is missing, so an existing file keeps its values
# (changing SECRET_KEY_BASE or the encryption keys later breaks sessions/2FA).
ensure_secret() {
  grep -q "^$1=" "$ENV_FILE" || printf '%s=%s\n' "$1" "$(openssl rand -hex "$2")" >>"$ENV_FILE"
}
ensure_secret SECRET_KEY_BASE 64
ensure_secret POSTGRES_PASSWORD 24
ensure_secret REDIS_PASSWORD 24
# Active Record encryption (required for MFA/2FA); same shape as
# `rails db:encryption:init`: 32 alphanumeric characters each.
ensure_secret ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY 16
ensure_secret ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY 16
ensure_secret ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT 16
chmod 600 "$ENV_FILE"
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
  -e ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY="$ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY"
  -e ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY="$ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY"
  -e ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT="$ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT"
  -e ACTIVE_STORAGE_SERVICE=local
  -e ENABLE_ACCOUNT_SIGNUP=false
  -e VIPS_BLOCK_UNTRUSTED=1
)
# Optional settings, passed only when set: put them in $ENV_FILE (kept across
# runs) or export them before running.
#   SMTP for outgoing mail; FB_* for Messenger (v4.20+ rejects Messenger
#   webhooks without FB_APP_SECRET); SLACK_* for the Slack integration
#   (v4.21 asks for SLACK_SIGNING_SECRET).
for v in MAILER_SENDER_EMAIL SMTP_ADDRESS SMTP_PORT SMTP_USERNAME SMTP_PASSWORD \
         SMTP_AUTHENTICATION SMTP_ENABLE_STARTTLS_AUTO SMTP_DOMAIN \
         FB_APP_ID FB_APP_SECRET FB_VERIFY_TOKEN \
         SLACK_CLIENT_ID SLACK_CLIENT_SECRET SLACK_SIGNING_SECRET; do
  if [[ -n "${!v:-}" ]]; then APP_ENV+=(-e "$v=${!v}"); fi
done

# --- 2. Images, network, volumes --------------------------------------------
log "Pulling images"
docker pull "$CHATWOOT_IMAGE"
docker pull "$POSTGRES_IMAGE"
docker pull "$REDIS_IMAGE"
[[ "$CADDY" == "1" ]] && docker pull "$CADDY_IMAGE"

docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
for vol in "${PREFIX}-pgdata" "${PREFIX}-redisdata" "${PREFIX}-storage" \
           "${PREFIX}-caddy-data" "${PREFIX}-caddy-config"; do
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

# --- 3b. Upgrade guard: no silent downgrade, backup before migrating --------
current_image="$(docker inspect -f '{{.Config.Image}}' "$WEB" 2>/dev/null || true)"
if [[ -n "$current_image" && "$current_image" != "$CHATWOOT_IMAGE" ]]; then
  cur="${current_image##*:}"; cur="${cur%-ce}"
  new="${CHATWOOT_IMAGE##*:}"; new="${new%-ce}"
  if [[ "$cur" =~ ^v[0-9] && "$new" =~ ^v[0-9] && "${ALLOW_DOWNGRADE:-0}" != "1" ]] \
     && [[ "$(printf '%s\n%s\n' "$cur" "$new" | sort -V | tail -n 1)" != "$new" ]]; then
    die "running ${cur}, asked for ${new}: Chatwoot cannot migrate a database back. Set ALLOW_DOWNGRADE=1 only on an empty install."
  fi

  mkdir -p "${DATA_DIR}/backups"
  backup="${DATA_DIR}/backups/chatwoot-${cur}-$(date +%Y%m%d%H%M%S).dump"
  log "Upgrading ${cur} -> ${new}: backing up the database to ${backup}"
  (umask 077 && docker exec "$PG" pg_dump -U chatwoot -Fc chatwoot >"$backup")
  log "Backup done ($(du -h "$backup" | cut -f1)). Restore with:"
  log "  docker exec -i $PG pg_restore -U chatwoot -d chatwoot --clean --if-exists < $backup"
fi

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

# --- 6. Health check (Rails itself, before putting the proxy in front) -------
log "Waiting for Chatwoot to answer"
# Same check as the official guide (curl localhost:3000/api from the host);
# falls back to wget inside the container when the host has no curl.
rails_answers() {
  if command -v curl >/dev/null; then
    curl -fsS -o /dev/null "http://127.0.0.1:${HOST_PORT}/api" 2>/dev/null
  else
    docker exec "$WEB" wget -qO- http://127.0.0.1:3000/api >/dev/null 2>&1
  fi
}
ready=0
for _ in $(seq 1 60); do
  if rails_answers; then
    ready=1
    break
  fi
  sleep 3
done
if [[ $ready -ne 1 ]]; then
  docker logs --tail 50 "$WEB" >&2
  die "Chatwoot did not answer on /api after 3 minutes"
fi

# --- 7. Caddy reverse proxy (TLS + WebSockets for /cable) -------------------
# The Chatwoot site, shared by both Caddy modes. $1 = upstream host:port.
site_block() {
  cat <<EOF
${DOMAIN} {
    encode zstd gzip

    # No request body limit (the official nginx config sets
    # client_max_body_size 0; Caddy has none by default). Caddy passes
    # WebSocket upgrades (ActionCable on /cable), headers with underscores
    # (api_access_token) and X-Forwarded-For/Proto on its own, with no read
    # timeout, so none of the guide's nginx proxy_* lines are needed here.
    reverse_proxy $1 {
        health_uri /api
        health_interval 30s
    }

    header {
        Strict-Transport-Security "max-age=31536000"
        -Server
    }
}
EOF
}

# Caddy as a system service, from Caddy's official package repository.
install_caddy() {
  # shellcheck disable=SC1091
  . /etc/os-release
  log "Installing Caddy on ${PRETTY_NAME:-$ID}"
  if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y ca-certificates curl gnupg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
      | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
      >/etc/apt/sources.list.d/caddy-stable.list
    chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -y
    apt-get install -y caddy
  elif command -v dnf >/dev/null; then
    dnf -y install 'dnf-command(copr)'
    dnf -y copr enable @caddy/caddy
    dnf -y install caddy
  else
    die "cannot install Caddy on '$ID'; see https://caddyserver.com/docs/install"
  fi
}

if [[ "$CADDY" == "host" ]]; then
  # A Caddy container from an earlier run would hold ports 80/443.
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  command -v caddy >/dev/null || install_caddy

  main=/etc/caddy/Caddyfile
  site_file="/etc/caddy/sites/${PREFIX}.caddy"
  mkdir -p /etc/caddy/sites
  log "Writing $site_file for $DOMAIN"
  site_block "127.0.0.1:${HOST_PORT}" >"$site_file"
  # The caddy service runs as the "caddy" user: it must be able to read these.
  chmod 755 /etc/caddy/sites
  chmod 644 "$site_file"

  # Fresh install: the package's demo Caddyfile is replaced (a copy is kept).
  # Existing Caddyfile with your own sites: only an import line is appended.
  if [[ ! -f "$main" ]] || grep -q '/usr/share/caddy' "$main"; then
    [[ -f "$main" ]] && cp "$main" "${main}.dist.$(date +%Y%m%d%H%M%S)"
    {
      if [[ -n "$ACME_EMAIL" ]]; then printf '{\n    email %s\n}\n\n' "$ACME_EMAIL"; fi
      echo 'import sites/*.caddy'
    } >"$main"
  elif ! grep -qF 'import sites/*.caddy' "$main"; then
    printf '\nimport sites/*.caddy\n' >>"$main"
  fi

  caddy validate --config "$main" --adapter caddyfile >/dev/null \
    || die "Caddy config is invalid: $main and $site_file"
  systemctl enable caddy >/dev/null 2>&1
  systemctl reload caddy 2>/dev/null || systemctl restart caddy

  log "Waiting for the certificate and ${FRONTEND_URL}/api"
  for _ in $(seq 1 40); do
    if curl -fsS -o /dev/null --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/api" 2>/dev/null; then
      log "Chatwoot ${CHATWOOT_IMAGE##*:} is up behind Caddy $(caddy version | cut -d' ' -f1): ${FRONTEND_URL}"
      log "Open it and create the first admin account."
      exit 0
    fi
    sleep 3
  done
  journalctl -u caddy -n 50 --no-pager >&2 || true
  die "Chatwoot runs, but ${FRONTEND_URL} is not reachable yet: check DNS for ${DOMAIN} and ports 80/443"
fi

if [[ "$CADDY" == "1" ]]; then
  log "Writing $CADDYFILE for $DOMAIN"
  {
    if [[ -n "$ACME_EMAIL" ]]; then
      printf '{\n    email %s\n}\n\n' "$ACME_EMAIL"
    fi
    site_block "${WEB}:3000"
  } >"$CADDYFILE"

  docker run --rm -v "${CADDYFILE}:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null \
    || die "Caddyfile is invalid: $CADDYFILE"

  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  log "Starting Caddy on :80 and :443"
  docker run -d --name "$PROXY" --network "$NET" --restart unless-stopped \
    -p 80:80 -p 443:443 -p 443:443/udp \
    -v "${CADDYFILE}:/etc/caddy/Caddyfile:ro" \
    -v "${PREFIX}-caddy-data:/data" \
    -v "${PREFIX}-caddy-config:/config" \
    "$CADDY_IMAGE" >/dev/null

  log "Waiting for the certificate and ${FRONTEND_URL}/api"
  for _ in $(seq 1 40); do
    if docker exec "$PROXY" wget -qO- "https://${DOMAIN}/api" >/dev/null 2>&1; then
      log "Chatwoot ${CHATWOOT_IMAGE##*:} is up: ${FRONTEND_URL}"
      log "Open it and create the first admin account."
      exit 0
    fi
    sleep 3
  done
  docker logs --tail 50 "$PROXY" >&2
  die "Chatwoot runs, but ${FRONTEND_URL} is not reachable yet: check DNS for ${DOMAIN} and ports 80/443"
fi

log "Chatwoot ${CHATWOOT_IMAGE##*:} is up on ${BIND_ADDR}:${HOST_PORT}"
log "Point your proxy at it, e.g. in your Caddyfile:  ${DOMAIN} { reverse_proxy ${BIND_ADDR}:${HOST_PORT} }"
