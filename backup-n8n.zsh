#!/usr/bin/env zsh
# Full backup for n8n + Postgres (Docker)
# - Dumps Postgres (logical dump) to SQL.gz
# - Copies n8n app folder (/home/node/.n8n)
# - Optional physical snapshot of the Postgres volume (requires stopping Postgres)
# Usage:
#   ./backup_n8n.zsh                  # logical DB dump + .n8n backup
#   ./backup_n8n.zsh -d ./backups     # choose backup directory
#   ./backup_n8n.zsh --physical       # also snapshot the postgres volume (brief downtime)
#   ./backup_n8n.zsh --keep 7         # prune older backups (keep last N days)
# Combine flags as needed.

set -euo pipefail

### ────────────────────────── Config (edit if needed) ──────────────────────────
# Docker container names (as in your docker-compose.yml)
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-postgres-n8n}"
N8N_CONTAINER="${N8N_CONTAINER:-n8n}"

# DB creds (fallbacks match your compose defaults)
PGUSER="${POSTGRES_USER:-n8n}"
PGDB="${POSTGRES_DB:-n8n}"

# Backup root directory (can be overridden with -d)
BACKUP_ROOT="${BACKUP_ROOT:-./backups}"

# Named volume for Postgres (only used when --physical)
POSTGRES_VOLUME_NAME="${POSTGRES_VOLUME_NAME:-postgres_data}"

# How many days to keep (used when --keep N)
RETENTION_DAYS=""
DO_PHYSICAL_SNAPSHOT="false"
### ─────────────────────────────────────────────────────────────────────────────

# Colors
bold() { print -P "%B$*%b"; }
info() { print -P "%F{cyan}➜%f $*"; }
ok()   { print -P "%F{green}✔%f $*"; }
warn() { print -P "%F{yellow}⚠%f $*"; }
err()  { print -P "%F{red}✖%f $*"; }

die() { err "$*"; exit 1; }

# Parse args
BACKUP_DIR_OVERRIDE=""
while (( $# > 0 )); do
  case "${1:-}" in
    -d|--dir) BACKUP_DIR_OVERRIDE="${2:-}"; shift 2 ;;
    --physical) DO_PHYSICAL_SNAPSHOT="true"; shift ;;
    --keep) RETENTION_DAYS="${2:-}"; shift 2 ;;
    -h|--help)
      cat <<EOF
Usage: $0 [options]

Options:
  -d, --dir <path>     Backup root directory (default: ${BACKUP_ROOT})
  --physical           Also snapshot the Postgres volume (requires short downtime)
  --keep <days>        Prune backups older than <days> from the backup root
  -h, --help           Show this help

Environment overrides:
  POSTGRES_CONTAINER, N8N_CONTAINER, POSTGRES_USER, POSTGRES_DB,
  BACKUP_ROOT, POSTGRES_VOLUME_NAME
EOF
      exit 0;;
    *) die "Unknown option: $1";;
  esac
done

# Resolve backup dir
[[ -n "$BACKUP_DIR_OVERRIDE" ]] && BACKUP_ROOT="$BACKUP_DIR_OVERRIDE"
DATE_STR="$(date +%F_%H-%M-%S)"
DEST_DIR="${BACKUP_ROOT}/n8n_backup_${DATE_STR}"
mkdir -p "$DEST_DIR"

bold "n8n full backup"
info "Destination: $DEST_DIR"

# Sanity checks
command -v docker >/dev/null 2>&1 || die "Docker is required."
docker ps >/dev/null 2>&1 || die "Docker daemon not reachable."

container_exists() { docker ps -a --format '{{.Names}}' | grep -Fxq "$1"; }
container_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }
require_running_container() {
  local container="$1"
  info "Checking required container '$container'..."
  if container_running "$container"; then
    ok "Container '$container' is up."
    return 0
  fi

  warn "Container '$container' is not up."
  die "This container is mandatory for backup. Start it first (docker start $container or docker compose up -d). Backup will not work while it is down."
}

container_exists "$N8N_CONTAINER" || die "Container '$N8N_CONTAINER' not found."
container_exists "$POSTGRES_CONTAINER" || die "Container '$POSTGRES_CONTAINER' not found."

bold "Pre-flight: Required containers"
require_running_container "$N8N_CONTAINER"
require_running_container "$POSTGRES_CONTAINER"

# 0) Backup local config files used for deploy/rollback
bold "Step 0/3: Local deploy config"
if [[ -f "docker-compose.yml" ]]; then
  cp "docker-compose.yml" "${DEST_DIR}/docker-compose.yml"
  ok "Saved docker-compose.yml"
else
  warn "docker-compose.yml not found in current directory; skipping."
fi

if [[ -f ".env" ]]; then
  cp ".env" "${DEST_DIR}/.env"
  ok "Saved .env"
else
  warn ".env not found in current directory; skipping."
fi

# 1) Logical dump of Postgres (no downtime)
bold "Step 1/3: Postgres logical dump"
SQL_PATH="${DEST_DIR}/postgres_${PGDB}_${DATE_STR}.sql.gz"
info "Dumping DB '$PGDB' from '$POSTGRES_CONTAINER' → $SQL_PATH"
# pg_dump inside the container, stream to host and gzip
docker exec -i "$POSTGRES_CONTAINER" pg_dump -U "$PGUSER" "$PGDB" | gzip > "$SQL_PATH"
ok "Postgres dump saved: ${SQL_PATH}"

# Optional checksum
( cd "$DEST_DIR" && sha256sum "$(basename "$SQL_PATH")" > "$(basename "$SQL_PATH").sha256" ) || true

# 2) Copy n8n app folder (.n8n)
bold "Step 2/3: n8n app folder (.n8n)"
APP_DST="${DEST_DIR}/n8n_app"
mkdir -p "$APP_DST"
info "Copying /home/node/.n8n from '$N8N_CONTAINER' → $APP_DST"
docker compose cp "$N8N_CONTAINER":/home/node/.n8n "$APP_DST" 2>/dev/null \
  || docker cp "$N8N_CONTAINER":/home/node/.n8n "$APP_DST"
ok "n8n app data saved: ${APP_DST}/.n8n"

# Quick tip about legacy SQLite file
if [[ -f "${APP_DST}/.n8n/database.sqlite" ]]; then
  warn "Found .n8n/database.sqlite — likely legacy if you're on Postgres. Kept for safety."
fi

# 3) (Optional) Physical snapshot of the Postgres volume
if [[ "$DO_PHYSICAL_SNAPSHOT" == "true" ]]; then
  bold "Step 3/3: Physical snapshot of '${POSTGRES_VOLUME_NAME}'"
  SNAP_PATH="${DEST_DIR}/postgres_volume_${DATE_STR}.tar.gz"
  warn "This temporarily stops Postgres to ensure a consistent snapshot."
  info "Stopping Postgres container '$POSTGRES_CONTAINER'…"
  docker stop "$POSTGRES_CONTAINER" >/dev/null

  info "Archiving volume '${POSTGRES_VOLUME_NAME}' → $SNAP_PATH"
  docker run --rm \
    -v "${POSTGRES_VOLUME_NAME}:/var/lib/postgresql/data" \
    -v "$DEST_DIR":/backup \
    alpine sh -c 'tar czf /backup/postgres_volume_'"${DATE_STR}"'.tar.gz -C /var/lib/postgresql data'
  ok "Volume snapshot saved: ${SNAP_PATH}"

  info "Starting Postgres container '$POSTGRES_CONTAINER'…"
  docker start "$POSTGRES_CONTAINER" >/dev/null
  ok "Postgres restarted."
else
  bold "Step 3/3: Physical snapshot skipped (use --physical to enable)"
fi

# Prune older backups (optional)
if [[ -n "${RETENTION_DAYS}" ]]; then
  bold "Pruning backups older than ${RETENTION_DAYS} day(s) in ${BACKUP_ROOT}"
  find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'n8n_backup_*' -mtime +"${RETENTION_DAYS}" -print -exec rm -rf {} +
fi

ok "Backup complete."
print
bold "Restore quick notes:"
cat <<'EON'
1) Restore .n8n (encryption keys, settings)
   docker compose up -d n8n
   docker compose cp ./<backup_dir>/n8n_app/.n8n n8n:/home/node/.n8n

2) Restore Postgres (logical dump)
   gunzip -c ./<backup_dir>/postgres_<DB>_<DATE>.sql.gz | \
     docker exec -i postgres-n8n psql -U <PGUSER> -d <PGDB>

3) Restore Postgres (physical snapshot) — only if you used --physical
   docker volume create postgres_data_restored
   docker run --rm \
     -v postgres_data_restored:/var/lib/postgresql/data \
     -v ./<backup_dir>:/backup \
     alpine sh -c "rm -rf /var/lib/postgresql/data/* && \
                   tar xzf /backup/postgres_volume_<DATE>.tar.gz -C /var/lib/postgresql"
   # Then update your compose to use 'postgres_data_restored' or swap volume names.
EON
