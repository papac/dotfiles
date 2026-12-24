#!/usr/bin/env bash
# Deploy or upgrade Passbolt CE (passbolt/passbolt:5.19.0-1-ce) with plain Docker:
# MariaDB 10.11 + Passbolt on a private network, behind a Caddy reverse proxy
# that gets the TLS certificate automatically.
# Safe to re-run: the DB password is kept in $DATA_DIR/passbolt.env, the
# database and the GPG/JWT server keys live in named volumes, and only the
# Passbolt and Caddy containers are replaced (the entrypoint migrates the
# database on start).
#
# Installs Docker Engine first when it is missing (Debian, Ubuntu, Fedora,
# RHEL, CentOS, Rocky, Alma), re-running itself under sudo when needed.
#
# Usage (DNS A/AAAA record of the domain must already point at this host,
# ports 80 and 443 open):
#   PASSBOLT_URL=https://pass.example.com ACME_EMAIL=ops@example.com \
#   ADMIN_EMAIL=me@example.com ADMIN_FIRST_NAME=Ada ADMIN_LAST_NAME=Lovelace \
#   bash deploy-passbolt.sh
# Caddy modes:
#   CADDY=1    (default) Caddy in a Docker container, config in $DATA_DIR/Caddyfile
#   CADDY=host Caddy installed on the server as a systemd service (installed if
#              missing), site in /etc/caddy/sites/passbolt.caddy.
#              Use this mode for EVERY app when several share one server
#              (e.g. Chatwoot + Passbolt): one Caddy, one site file per app.
#   CADDY=0    no proxy: point your own at https://127.0.0.1:8443 (self-signed)
# SMTP (needed for notifications and account recovery): put EMAIL_* in
# $DATA_DIR/passbolt.env or export them, e.g.
#   EMAIL_DEFAULT_FROM=pass@example.com EMAIL_TRANSPORT_DEFAULT_HOST=smtp.example.com
#   EMAIL_TRANSPORT_DEFAULT_PORT=587 EMAIL_TRANSPORT_DEFAULT_TLS=true
#   EMAIL_TRANSPORT_DEFAULT_USERNAME=... EMAIL_TRANSPORT_DEFAULT_PASSWORD=...
set -Eeuo pipefail

PASSBOLT_IMAGE="passbolt/passbolt:${PASSBOLT_VERSION:-5.19.0-1-ce}"
MARIADB_IMAGE="${MARIADB_IMAGE:-mariadb:10.11}"
CADDY_IMAGE="${CADDY_IMAGE:-caddy:2-alpine}"

PASSBOLT_URL="${PASSBOLT_URL:-}"
CADDY="${CADDY:-1}"                   # 1 = Caddy container, host = Caddy service on the server, 0 = none
ACME_EMAIL="${ACME_EMAIL:-}"          # optional, for Let's Encrypt expiry notices
ADMIN_EMAIL="${ADMIN_EMAIL:-}"        # optional: create the first admin and print its setup link
ADMIN_FIRST_NAME="${ADMIN_FIRST_NAME:-Admin}"
ADMIN_LAST_NAME="${ADMIN_LAST_NAME:-Passbolt}"
HOST_PORT="${HOST_PORT:-8443}"        # Passbolt's HTTPS port, published on 127.0.0.1 only
DATA_DIR="${DATA_DIR:-/opt/passbolt}"
PREFIX="${PREFIX:-passbolt}"

NET="${PREFIX}-net"
DB="${PREFIX}-db"
APP="${PREFIX}"
PROXY="${PREFIX}-caddy"
ENV_FILE="${DATA_DIR}/passbolt.env"
CADDYFILE="${DATA_DIR}/Caddyfile"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
# Say where a failing command stopped the script instead of exiting silently.
# shellcheck disable=SC2329  # called by the ERR trap below
on_err() {
  local rc=$? line=$1 cmd=$2
  printf '\033[1;31mERROR:\033[0m line %s exited %s: %s\n' "$line" "$rc" "$cmd" >&2
  exit "$rc"
}
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

[[ "$(uname -s)" == "Linux" ]] || die "this script targets a Linux server (on macOS use Docker Desktop)"

[[ "$PASSBOLT_URL" == https://* ]] || die "set PASSBOLT_URL=https://your.domain (Caddy serves it over TLS)"
DOMAIN="${PASSBOLT_URL#https://}"
DOMAIN="${DOMAIN%%/*}"
[[ -n "$DOMAIN" ]] || die "cannot read a domain from PASSBOLT_URL=$PASSBOLT_URL"
case "$CADDY" in 1|host|0) ;; *) die "CADDY must be 1, host or 0 (got '$CADDY')" ;; esac

# Root is needed to install packages, write $DATA_DIR and talk to the daemon.
# -E keeps PASSBOLT_URL, ADMIN_*, EMAIL_* … across sudo.
if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null || die "run as root (sudo is not installed)"
  exec sudo -E bash "$0" "$@"
fi

# GPG authentication breaks when the clock drifts (Passbolt requires NTP).
if command -v timedatectl >/dev/null \
   && [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)" == "no" ]]; then
  warn "the clock is not NTP-synchronised: run 'timedatectl set-ntp true', GPG logins fail on clock drift"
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
      dnf -y install dnf-plugins-core openssl curl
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
command -v curl >/dev/null || die "curl is required for the health checks"

# --- 1. Secrets (generated once, then reused) -------------------------------
mkdir -p "$DATA_DIR/backups"
if [[ ! -f "$ENV_FILE" ]]; then
  log "Generating secrets in $ENV_FILE"
  (umask 077 && : >"$ENV_FILE")
fi
grep -q '^DB_PASSWORD=' "$ENV_FILE" || printf 'DB_PASSWORD=%s\n' "$(openssl rand -hex 24)" >>"$ENV_FILE"
chmod 600 "$ENV_FILE"
chmod 700 "$DATA_DIR/backups"
# shellcheck disable=SC1090
source "$ENV_FILE"

APP_ENV=(
  -e APP_FULL_BASE_URL="$PASSBOLT_URL"
  -e DATASOURCES_DEFAULT_HOST="$DB"
  -e DATASOURCES_DEFAULT_USERNAME=passbolt
  -e DATASOURCES_DEFAULT_PASSWORD="$DB_PASSWORD"
  -e DATASOURCES_DEFAULT_DATABASE=passbolt
  -e PASSBOLT_SSL_FORCE=true
  # Caddy sets X-Forwarded-For; the container is reachable only through it.
  -e PASSBOLT_SECURITY_PROXIES_ACTIVE=true
)
# Optional SMTP, passed only when set (in $ENV_FILE or exported).
for v in EMAIL_DEFAULT_FROM_NAME EMAIL_DEFAULT_FROM EMAIL_DEFAULT_TRANSPORT \
         EMAIL_TRANSPORT_DEFAULT_URL EMAIL_TRANSPORT_DEFAULT_HOST EMAIL_TRANSPORT_DEFAULT_PORT \
         EMAIL_TRANSPORT_DEFAULT_USERNAME EMAIL_TRANSPORT_DEFAULT_PASSWORD \
         EMAIL_TRANSPORT_DEFAULT_TLS EMAIL_TRANSPORT_DEFAULT_TIMEOUT; do
  if [[ -n "${!v:-}" ]]; then APP_ENV+=(-e "$v=${!v}"); fi
done
if [[ -z "${EMAIL_TRANSPORT_DEFAULT_HOST:-}${EMAIL_TRANSPORT_DEFAULT_URL:-}" ]]; then
  warn "no SMTP configured: Passbolt cannot send notifications or account-recovery emails"
fi

# --- 2. Images, network, volumes --------------------------------------------
log "Pulling images"
docker pull "$PASSBOLT_IMAGE"
docker pull "$MARIADB_IMAGE"
if [[ "$CADDY" == "1" ]]; then docker pull "$CADDY_IMAGE"; fi

docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
for vol in "${PREFIX}-dbdata" "${PREFIX}-gpg" "${PREFIX}-jwt" \
           "${PREFIX}-caddy-data" "${PREFIX}-caddy-config"; do
  docker volume inspect "$vol" >/dev/null 2>&1 || docker volume create "$vol" >/dev/null
done

running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }
db_sql() { docker exec -e MYSQL_PWD="$DB_PASSWORD" "$DB" mariadb -h 127.0.0.1 -u passbolt "$@"; }

# --- 3. MariaDB (left alone if already running) ------------------------------
if ! running "$DB"; then
  docker rm -f "$DB" >/dev/null 2>&1 || true
  log "Starting MariaDB"
  docker run -d --name "$DB" --network "$NET" --restart unless-stopped \
    -e MYSQL_RANDOM_ROOT_PASSWORD=true \
    -e MYSQL_DATABASE=passbolt \
    -e MYSQL_USER=passbolt \
    -e MYSQL_PASSWORD="$DB_PASSWORD" \
    -v "${PREFIX}-dbdata:/var/lib/mysql" \
    "$MARIADB_IMAGE" >/dev/null
fi

# TCP on 127.0.0.1 only answers once the real server is up (not the init one).
log "Waiting for MariaDB"
for i in $(seq 1 60); do
  db_sql -e 'SELECT 1' passbolt >/dev/null 2>&1 && break
  [[ $i -eq 60 ]] && die "MariaDB did not become ready (docker logs $DB)"
  sleep 2
done

backup_keys() {   # $1 = label in the file names
  local stamp; stamp="$(date +%Y%m%d%H%M%S)"
  (umask 077 \
    && docker cp "$APP:/etc/passbolt/gpg" - >"$DATA_DIR/backups/passbolt-$1-gpg-$stamp.tar" \
    && docker cp "$APP:/etc/passbolt/jwt" - >"$DATA_DIR/backups/passbolt-$1-jwt-$stamp.tar")
}

# --- 3b. Upgrade guard: no silent downgrade, backup before migrating --------
current_image="$(docker inspect -f '{{.Config.Image}}' "$APP" 2>/dev/null || true)"
if [[ -n "$current_image" && "$current_image" != "$PASSBOLT_IMAGE" ]]; then
  cur="${current_image##*:}"; cur="${cur%%-ce*}"
  new="${PASSBOLT_IMAGE##*:}"; new="${new%%-ce*}"
  if [[ "$cur" =~ ^[0-9] && "$new" =~ ^[0-9] && "${ALLOW_DOWNGRADE:-0}" != "1" ]] \
     && [[ "$(printf '%s\n%s\n' "$cur" "$new" | sort -V | tail -n 1)" != "$new" ]]; then
    die "running ${cur}, asked for ${new}: Passbolt cannot migrate a database back. Set ALLOW_DOWNGRADE=1 only on an empty install."
  fi

  stamp="$(date +%Y%m%d%H%M%S)"
  dump="$DATA_DIR/backups/passbolt-${cur}-db-${stamp}.sql"
  log "Upgrading ${cur} -> ${new}: backing up the database and server keys to $DATA_DIR/backups"
  (umask 077 && docker exec -e MYSQL_PWD="$DB_PASSWORD" "$DB" \
     mariadb-dump -h 127.0.0.1 -u passbolt --single-transaction --routines passbolt >"$dump")
  backup_keys "$cur"
  log "Backup done. To roll back to ${cur}:"
  log "  docker stop $APP"
  log "  docker exec -e MYSQL_PWD=\$DB_PASSWORD $DB mariadb -h 127.0.0.1 -u passbolt -e 'DROP DATABASE passbolt; CREATE DATABASE passbolt'"
  log "  docker exec -i -e MYSQL_PWD=\$DB_PASSWORD $DB mariadb -h 127.0.0.1 -u passbolt passbolt < $dump"
  log "  PASSBOLT_VERSION=${current_image##*:} ALLOW_DOWNGRADE=1 PASSBOLT_URL=$PASSBOLT_URL bash $0"
  log "  (DB_PASSWORD is in $ENV_FILE)"
fi

# --- 4. Passbolt (replaced on every run; install or migrate happens on start)
first_install=0
if [[ -z "$current_image" ]]; then first_install=1; fi

docker rm -f "$APP" >/dev/null 2>&1 || true
log "Starting Passbolt (HTTPS published on 127.0.0.1:${HOST_PORT})"
docker run -d --name "$APP" --network "$NET" --restart unless-stopped \
  "${APP_ENV[@]}" \
  -v "${PREFIX}-gpg:/etc/passbolt/gpg" \
  -v "${PREFIX}-jwt:/etc/passbolt/jwt" \
  -p "127.0.0.1:${HOST_PORT}:443" \
  "$PASSBOLT_IMAGE" \
  /usr/bin/wait-for.sh -t 0 "${DB}:3306" -- /docker-entrypoint.sh >/dev/null

# --- 5. Health check (first start generates the server GPG key: be patient) --
log "Waiting for Passbolt to answer"
ready=0
for _ in $(seq 1 100); do
  if curl -fsSk -o /dev/null "https://127.0.0.1:${HOST_PORT}/healthcheck/status.json" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 3
done
if [[ $ready -ne 1 ]]; then
  docker logs --tail 80 "$APP" >&2
  die "Passbolt did not answer on /healthcheck/status.json after 5 minutes"
fi

# The server keys are irreplaceable: keep a copy right after they are created.
if [[ $first_install -eq 1 ]]; then
  backup_keys "initial"
  log "Server GPG/JWT keys copied to $DATA_DIR/backups (store them off this server too)"
fi

# --- 6. Caddy reverse proxy ---------------------------------------------------
# The Passbolt site, shared by both Caddy modes. $1 = upstream host:port.
# Caddy talks HTTPS to the container's own (self-signed) certificate, so
# Passbolt sees a real HTTPS request; verification is skipped because that
# hop never leaves this host.
site_block() {
  cat <<EOF
${DOMAIN} {
    encode zstd gzip

    reverse_proxy https://$1 {
        transport http {
            tls_insecure_skip_verify
        }
        health_uri /healthcheck/status.json
        health_interval 30s
    }

    header {
        Strict-Transport-Security "max-age=31536000"
        -Server
    }
}
EOF
}

# Another app's Caddy container (e.g. chatwoot-caddy) holding 443 blocks this one.
other_on_443="$(docker ps --format '{{.Names}} {{.Ports}}' | awk -v me="$PROXY" '$1 != me && /:443->/ {print $1}')"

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

wait_public() {   # "$@" = command that fetches https://$DOMAIN/healthcheck/status.json
  log "Waiting for the certificate and ${PASSBOLT_URL}"
  for _ in $(seq 1 40); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 3
  done
  return 1
}

finish() {
  log "Passbolt ${PASSBOLT_IMAGE##*:} is up: ${PASSBOLT_URL}"
  if [[ -n "$ADMIN_EMAIL" ]]; then
    log "Registering the first admin ${ADMIN_EMAIL}"
    local cmd
    cmd="/usr/share/php/passbolt/bin/cake passbolt register_user -u $(printf %q "$ADMIN_EMAIL") -f $(printf %q "$ADMIN_FIRST_NAME") -l $(printf %q "$ADMIN_LAST_NAME") -r admin"
    if ! docker exec "$APP" su -m -c "$cmd" -s /bin/sh www-data; then
      warn "register_user failed (the user may already exist); see the output above"
    fi
  else
    log "Create the first admin (prints a setup link to open in the browser):"
    log "  docker exec $APP su -m -c \"/usr/share/php/passbolt/bin/cake passbolt register_user -u you@example.com -f First -l Last -r admin\" -s /bin/sh www-data"
  fi
  exit 0
}

if [[ "$CADDY" == "host" ]]; then
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  [[ -z "$other_on_443" ]] || die "container(s) ${other_on_443} hold port 443: re-deploy them with CADDY=host so one system Caddy serves every app"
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

  if wait_public curl -fsS --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/healthcheck/status.json"; then
    finish
  fi
  journalctl -u caddy -n 50 --no-pager >&2 || true
  die "Passbolt runs, but ${PASSBOLT_URL} is not reachable yet: check DNS for ${DOMAIN} and ports 80/443"
fi

if [[ "$CADDY" == "1" ]]; then
  [[ -z "$other_on_443" ]] || die "container(s) ${other_on_443} already hold port 443: to run several apps on one server, deploy each with CADDY=host"
  if systemctl is-active --quiet caddy 2>/dev/null; then
    die "a system Caddy service already holds ports 80/443: deploy with CADDY=host to add Passbolt to it"
  fi

  log "Writing $CADDYFILE for $DOMAIN"
  {
    if [[ -n "$ACME_EMAIL" ]]; then
      printf '{\n    email %s\n}\n\n' "$ACME_EMAIL"
    fi
    site_block "${APP}:443"
  } >"$CADDYFILE"
  chmod 644 "$CADDYFILE"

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

  if wait_public docker exec "$PROXY" wget -qO- "https://${DOMAIN}/healthcheck/status.json"; then
    finish
  fi
  docker logs --tail 50 "$PROXY" >&2
  die "Passbolt runs, but ${PASSBOLT_URL} is not reachable yet: check DNS for ${DOMAIN} and ports 80/443"
fi

log "No proxy (CADDY=0): point yours at https://127.0.0.1:${HOST_PORT} (self-signed certificate)"
finish
