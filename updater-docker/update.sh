#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${NEOFEEDER_UPDATER_CONFIG:-${SCRIPT_DIR}/updater.env}"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

# Default values. COMPOSE_DIR is resolved after CLI arguments are parsed.
PARENT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
UPDATE_DIR="${UPDATE_DIR:-${SCRIPT_DIR}/data}"
COMPOSE_DIR="${COMPOSE_DIR:-}"
DOWNLOAD_BASE_URL="${DOWNLOAD_BASE_URL:-http://download-pddikti.payungtekno.com/patches}"

SERVICE_NAME="${SERVICE_NAME:-app-pddikti}"
IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-neofeeder}"
VERSION_ENV_FILE="${VERSION_ENV_FILE:-}"
VERSION_VARIABLE="${VERSION_VARIABLE:-APP_VERSION}"
HEALTH_TIMEOUT_SECONDS="${HEALTH_TIMEOUT_SECONDS:-120}"
BACKUP_RETENTION="${BACKUP_RETENTION:-1}"
ALLOW_HTTP="${ALLOW_HTTP:-true}"
PRESERVE_PATHS="${PRESERVE_PATHS:-.env,data,uploads,storage,pgsql,prefill_pddikti,update,docker-compose.yml,docker-compose.yaml,compose.yml,compose.yaml,Dockerfile,updater-docker}"

# Parse CLI arguments if provided directly
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|-v)
      CLI_TARGET_VERSION="$2"
      shift 2
      ;;
    --compose-dir)
      COMPOSE_DIR="$2"
      shift 2
      ;;
    --update-dir)
      UPDATE_DIR="$2"
      shift 2
      ;;
    --service-name)
      SERVICE_NAME="$2"
      shift 2
      ;;
    --download-base-url)
      DOWNLOAD_BASE_URL="$2"
      shift 2
      ;;
    --allow-http)
      ALLOW_HTTP="$2"
      shift 2
      ;;
    --help|-h)
      cat <<'EOF'
Penggunaan: update.sh [opsi]
  --version VERSION           Versi target, misalnya v3.1.0
  --compose-dir DIREKTORI     Folder yang berisi docker-compose.yml/compose.yml
  --update-dir DIREKTORI      Folder request, status, unduhan, dan backup
  --service-name NAMA         Nama service Compose aplikasi
  --download-base-url URL     Lokasi paket patch Docker
  --allow-http true|false     Izinkan sumber HTTP non-TLS
EOF
      exit 0
      ;;
    *)
      shift
      ;;
  esac
done

find_compose_dir() {
  local candidate
  for candidate in \
    "${COMPOSE_DIR:-}" \
    "${NEOFEEDER_COMPOSE_DIR:-}" \
    "$PARENT_DIR" \
    "/opt/neofeeder" \
    "$(pwd)"; do
    [[ -n "$candidate" ]] || continue
    if [[ -f "$candidate/docker-compose.yml" || -f "$candidate/docker-compose.yaml" || -f "$candidate/compose.yml" || -f "$candidate/compose.yaml" ]]; then
      (cd -- "$candidate" && pwd)
      return 0
    fi
  done
  return 1
}

COMPOSE_DIR="$(find_compose_dir || true)"
if [[ -z "$COMPOSE_DIR" ]]; then
  echo "Direktori Docker Compose tidak ditemukan. Gunakan --compose-dir atau NEOFEEDER_COMPOSE_DIR." >&2
  exit 1
fi

VERSION_ENV_FILE="${VERSION_ENV_FILE:-${COMPOSE_DIR}/.env}"
REQUEST_FILE="${UPDATE_DIR}/request.json"
STATE_FILE="${UPDATE_DIR}/state.json"
LOCK_FILE="${UPDATE_DIR}/updater.lock"
DOWNLOAD_DIR="${UPDATE_DIR}/downloads"
BACKUP_DIR="${UPDATE_DIR}/backups"
mkdir -p "$UPDATE_DIR" "$DOWNLOAD_DIR" "$BACKUP_DIR"

if docker compose version >/dev/null 2>&1; then
  COMPOSE_COMMAND=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_COMMAND=(docker-compose)
else
  echo "Docker Compose tidak tersedia." >&2
  exit 1
fi

compose() {
  "${COMPOSE_COMMAND[@]}" --project-directory "$COMPOSE_DIR" "$@"
}

# Windows bind mounts do not reliably support Unix ownership preservation.
# Copy content and modes without forcing source UID/GID metadata.
copy_path() {
  local source_path="$1"
  local destination_path="$2"
  if [[ -d "$source_path" ]]; then
    mkdir -p "$destination_path"
    cp -R --no-preserve=ownership "$source_path"/. "$destination_path"/
  else
    mkdir -p "$(dirname -- "$destination_path")"
    cp -f --no-preserve=ownership "$source_path" "$destination_path"
  fi
}

if ! compose config --quiet; then
  echo "Konfigurasi Docker Compose tidak valid di ${COMPOSE_DIR}." >&2
  exit 1
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Updater lain masih berjalan." >&2
  exit 0
fi

for command_name in jq wget sha256sum unzip docker; do
  command -v "$command_name" >/dev/null 2>&1 || {
    echo "Perintah wajib tidak tersedia: $command_name" >&2
    exit 1
  }
done

cleanup_temporary_files() {
  # Only remove updater-owned artifacts inside UPDATE_DIR.
  find "$UPDATE_DIR" -mindepth 1 -maxdepth 1 -type d -name 'extract-*' -exec rm -rf -- {} +
  find "$DOWNLOAD_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

# Clean leftovers from an interrupted/failed previous attempt after obtaining
# the updater lock, so an active extraction can never be removed.
cleanup_temporary_files

write_state() {
  local status="$1"
  local phase="$2"
  local message="$3"
  local temporary="${STATE_FILE}.$$.$RANDOM.tmp"

  jq -n \
    --arg request_id "$REQUEST_ID" \
    --arg target_version "$TARGET_VERSION" \
    --arg status "$status" \
    --arg phase "$phase" \
    --arg message "$message" \
    --arg updated_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
    '{schema_version:1, request_id:$request_id, target_version:$target_version, status:$status, phase:$phase, message:$message, updated_at:$updated_at}' \
    > "$temporary"
  chmod 640 "$temporary"
  mv -f "$temporary" "$STATE_FILE"
}

fail_update() {
  local line="$1"
  local exit_code="$2"
  trap - ERR
  local rollback_message=""

  if [[ "${MIGRATION_POSSIBLE:-false}" != "true" && "${BACKUP_CREATED:-false}" == "true" && -d "${CURRENT_BACKUP_PATH:-}" ]]; then
    write_state "rollback" "rollback" "Terjadi kegagalan pada langkah ${line}. Memulihkan backup..."
    # Restore files from backup
    copy_path "${CURRENT_BACKUP_PATH}" "${COMPOSE_DIR}" || true
    if [[ -f "${VERSION_ENV_FILE}.pre-update" ]]; then
      mv -f "${VERSION_ENV_FILE}.pre-update" "$VERSION_ENV_FILE" || true
    fi
    compose build "$SERVICE_NAME" >/dev/null 2>&1 || true
    compose up -d --no-deps "$SERVICE_NAME" >/dev/null 2>&1 || true
    rollback_message=" Versi sebelumnya telah berhasil dipulihkan secara otomatis."
  fi

  if [[ "${MIGRATION_POSSIBLE:-false}" == "true" ]]; then
    rollback_message=" Rollback otomatis diblokir karena database mungkin sudah berubah. Aplikasi dan backup dipertahankan; periksa migrasi secara manual."
  fi
  write_state "failed" "failed" "Pembaruan gagal pada langkah ${line}.${rollback_message} Periksa updater.log pada server host."
  cleanup_temporary_files || true
  rm -f "$REQUEST_FILE"
  exit "$exit_code"
}

if [[ -n "${CLI_TARGET_VERSION:-}" && ! -f "$REQUEST_FILE" ]]; then
  REQUEST_ID="$(head -c 16 /dev/urandom | xxd -p 2>/dev/null || od -An -N16 -tx1 /dev/urandom | tr -d ' \n' || date +%s%N | md5sum | head -c 32)"
  TARGET_VERSION="$CLI_TARGET_VERSION"
  jq -n \
    --arg request_id "$REQUEST_ID" \
    --arg target_version "$TARGET_VERSION" \
    --arg requested_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
    '{schema_version:1, request_id:$request_id, target_version:$target_version, requested_at:$requested_at}' \
    > "$REQUEST_FILE"
fi

if [[ ! -f "$REQUEST_FILE" ]]; then
  exit 0
fi

REQUEST_ID="$(jq -er '.request_id | select(type == "string" and test("^[a-f0-9]{32}$"))' "$REQUEST_FILE" 2>/dev/null || true)"
TARGET_VERSION="$(jq -er '.target_version | select(type == "string" and test("^v?[0-9]+\\.[0-9]+\\.[0-9]+([+-][0-9A-Za-z.-]+)?$"))' "$REQUEST_FILE" 2>/dev/null || true)"

if [[ -z "$REQUEST_ID" || -z "$TARGET_VERSION" ]]; then
  REQUEST_ID="${REQUEST_ID:-00000000000000000000000000000000}"
  TARGET_VERSION="${TARGET_VERSION:-unknown}"
  write_state "failed" "preflight" "Format request.json tidak valid."
  rm -f "$REQUEST_FILE"
  exit 1
fi

# Normalisasi target version agar diawali v
if [[ "$TARGET_VERSION" != v* ]]; then
  TARGET_VERSION="v${TARGET_VERSION}"
fi

BACKUP_CREATED=false
CURRENT_BACKUP_PATH=""
trap 'fail_update "$LINENO" "$?"' ERR

if [[ "$DOWNLOAD_BASE_URL" != https://* && "$ALLOW_HTTP" != "true" ]]; then
  write_state "failed" "preflight" "URL pembaruan harus menggunakan HTTPS (atau aktifkan ALLOW_HTTP=true)."
  rm -f "$REQUEST_FILE"
  exit 1
fi

ARCHIVE_NAME="patch-docker-${TARGET_VERSION}.zip"
ARCHIVE_PATH="${DOWNLOAD_DIR}/${ARCHIVE_NAME}"
ARCHIVE_URL="${DOWNLOAD_BASE_URL%/}/${ARCHIVE_NAME}"
CHECKSUM_URL="${ARCHIVE_URL}.sha256"
CHECKSUM_PATH="${ARCHIVE_PATH}.sha256"

# 1. Download ZIP
write_state "downloading" "download" "Mengunduh paket pembaruan Docker ${ARCHIVE_NAME}..."
wget --timeout=60 --tries=3 -O "${ARCHIVE_PATH}.part" "$ARCHIVE_URL"
mv -f "${ARCHIVE_PATH}.part" "$ARCHIVE_PATH"

# 2. Checksum Verification (Opsional: Jika ada di server akan diverifikasi, jika tidak ada dilewati)
if wget --timeout=10 --tries=1 -q -O "${CHECKSUM_PATH}.part" "$CHECKSUM_URL" 2>/dev/null; then
  mv -f "${CHECKSUM_PATH}.part" "$CHECKSUM_PATH"
  EXPECTED_SHA256="$(grep -Eio '^[a-f0-9]{64}' "$CHECKSUM_PATH" | head -n 1 || true)"
  if [[ -n "$EXPECTED_SHA256" && "$EXPECTED_SHA256" =~ ^[a-f0-9]{64}$ ]]; then
    write_state "verifying" "verify" "Memverifikasi integritas checksum SHA256 paket..."
    ACTUAL_SHA256="$(sha256sum "$ARCHIVE_PATH" | awk '{print $1}')"
    if [[ "$EXPECTED_SHA256" != "$ACTUAL_SHA256" ]]; then
      write_state "failed" "verify" "Checksum SHA256 tidak cocok. File unduhan rusak atau tidak valid."
      rm -f "$REQUEST_FILE"
      exit 1
    fi
  fi
fi

# 3. Extraction to Temp Directory (Protected)
TEMP_EXTRACT_DIR="$(mktemp -d "${UPDATE_DIR}/extract-XXXXXX")"
write_state "extracting" "extract" "Mengekstrak isi paket pembaruan ke folder sementara..."
unzip -q -o "$ARCHIVE_PATH" -d "$TEMP_EXTRACT_DIR"

# 4. Backup Current App
write_state "backing_up" "backup" "Mencadangkan file aplikasi versi saat ini..."
BACKUP_TIMESTAMP="$(date +'%Y%m%d-%H%M%S')"
CURRENT_BACKUP_PATH="${BACKUP_DIR}/backup-${TARGET_VERSION}-${BACKUP_TIMESTAMP}"
mkdir -p "$CURRENT_BACKUP_PATH"

# Copy only replaceable application/configuration paths. Persistent and
# generated directories are deliberately excluded to avoid recursive backup.
for backup_item in "${COMPOSE_DIR}"/* "${COMPOSE_DIR}"/.*; do
  backup_name="$(basename "$backup_item")"
  case "$backup_name" in
    .|..|.git|node_modules|update|backups|pgsql|prefill_pddikti)
      continue
      ;;
  esac
  copy_path "$backup_item" "${CURRENT_BACKUP_PATH}/${backup_name}"
done
BACKUP_CREATED=true

if [[ -f "$VERSION_ENV_FILE" ]]; then
  cp -a "$VERSION_ENV_FILE" "${VERSION_ENV_FILE}.pre-update"
fi

# 5. Copy New Files (Preserving data & .env)
write_state "updating" "update_files" "Menyalin file pembaruan ke direktori aplikasi..."
# Cari sumber file di dalam folder ekstrak (bisa langsung atau di subfolder)
SOURCE_DIR="$TEMP_EXTRACT_DIR"
if [[ ! -f "${SOURCE_DIR}/docker-compose.yml" && -d "${SOURCE_DIR}/app" ]]; then
  SOURCE_DIR="${SOURCE_DIR}/app"
fi

# Copy files except preserved ones
IFS=',' read -ra PRESERVED_ARRAY <<< "$PRESERVE_PATHS"
for item in "$SOURCE_DIR"/* "$SOURCE_DIR"/.*; do
  base_item="$(basename "$item")"
  if [[ "$base_item" == "." || "$base_item" == ".." ]]; then
    continue
  fi
  is_preserved=false
  for p in "${PRESERVED_ARRAY[@]}"; do
    if [[ "$base_item" == "$(echo "$p" | xargs)" ]]; then
      is_preserved=true
      break
    fi
  done
  if [[ "$is_preserved" == "false" ]]; then
    copy_path "$item" "${COMPOSE_DIR}/${base_item}"
  fi
done

# Update version env variable
if [[ -f "$VERSION_ENV_FILE" ]]; then
  if grep -qE "^${VERSION_VARIABLE}=" "$VERSION_ENV_FILE"; then
    sed -i "s/^${VERSION_VARIABLE}=.*/${VERSION_VARIABLE}=${TARGET_VERSION}/" "$VERSION_ENV_FILE"
  else
    printf '\n%s=%s\n' "$VERSION_VARIABLE" "$TARGET_VERSION" >> "$VERSION_ENV_FILE"
  fi
fi

# A process inside app-pddikti cannot safely recreate its own container.
# Hand the build/recreate phase to the Windows host worker through state.json.
if [[ -f "/.dockerenv" && "${ALLOW_SELF_RECREATE:-false}" != "true" ]]; then
  rm -rf "$TEMP_EXTRACT_DIR" "${ARCHIVE_PATH}" "${CHECKSUM_PATH}"
  rm -f "$REQUEST_FILE"
  BACKUP_CREATED=false
  write_state "awaiting_host" "host_build" "File pembaruan siap. Menunggu updater Windows membangun dan menjalankan container..."
  exit 0
fi

# 6. Docker Compose Build
write_state "building" "build" "Membangun ulang image Docker aplikasi (docker compose build)..."
compose build "$SERVICE_NAME"

# 7. Docker Compose Up
write_state "recreating" "recreate" "Menjalankan container aplikasi versi baru..."
MIGRATION_POSSIBLE=true
compose up -d --no-deps "$SERVICE_NAME"

# 8. Health Check
write_state "healthcheck" "healthcheck" "Memeriksa status dan kesehatan container aplikasi..."
deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
healthy=false

while (( SECONDS < deadline )); do
  container_id="$(compose ps -q "$SERVICE_NAME" 2>/dev/null || true)"
  if [[ -n "$container_id" ]]; then
    running="$(docker inspect --format '{{.State.Running}}' "$container_id" 2>/dev/null || echo "false")"
    health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_id" 2>/dev/null || echo "none")"
    if [[ "$running" == "true" ]]; then
      migration="$(docker exec "$container_id" sh -c 'if [ -f /app/scratch/data-update-state.json ]; then cat /app/scratch/data-update-state.json; else printf absent; fi')" || fail_update "$LINENO" 1
      if [[ "$migration" != "absent" ]]; then
        phase="$(printf '%s' "$migration" | jq -er '.phase | select(. == "waiting" or . == "running" or . == "finalizing" or . == "completed")')" || fail_update "$LINENO" 1
        if [[ "$phase" != "completed" ]]; then
          owner_pid="$(printf '%s' "$migration" | jq -er '.ownerPid | select(type == "number" and . > 0 and . == floor)')" || fail_update "$LINENO" 1
          docker exec "$container_id" sh -c 'kill -0 "$1"' sh "$owner_pid" || fail_update "$LINENO" 1
          write_state "healthcheck" "migration" "Menunggu migrasi database (${phase}); batas startup ditangguhkan."
          deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
          sleep 3
          continue
        fi
      fi
    fi
    if [[ "$running" == "true" && ("$health" == "healthy" || "$health" == "none") ]]; then
      healthy=true
      break
    fi
  fi
  sleep 3
done

if [[ "$healthy" != "true" ]]; then
  fail_update "$LINENO" 1
fi

# 9. Cleanup Temporary Files
rm -rf "$TEMP_EXTRACT_DIR" "${ARCHIVE_PATH}" "${CHECKSUM_PATH}"
if [[ -f "${VERSION_ENV_FILE}.pre-update" ]]; then
  rm -f "${VERSION_ENV_FILE}.pre-update"
fi
rm -f "$REQUEST_FILE"
BACKUP_CREATED=false

# Keep only the configured number of latest backups.
ls -dt "${BACKUP_DIR}"/backup-* 2>/dev/null | tail -n "+$((BACKUP_RETENTION + 1))" | xargs -r rm -rf

write_state "completed" "completed" "Pembaruan ke ${TARGET_VERSION} berhasil dan aplikasi sudah aktif normal."
exit 0
