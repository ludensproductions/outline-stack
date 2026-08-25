#!/bin/bash
set -Eeuo pipefail

# Run from the project root alongside sftp_backup.py

if [ -f .env ]; then
    set -a
    source .env
    set +a
fi

OUTLINE_VOLUME="${OUTLINE_VOLUME:?OUTLINE_VOLUME is required}"
SQL_USER="${SQL_USER:?SQL_USER is required}"
SQL_DBNAME="${SQL_DBNAME:?SQL_DBNAME is required}"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_ROOT="./backups"
WORK_DIR="${BACKUP_ROOT}/${OUTLINE_VOLUME}_${TIMESTAMP}"
ARCHIVE_PATH="${BACKUP_ROOT}/${OUTLINE_VOLUME}_${TIMESTAMP}.tar.gz"
STAGE_DIR=""

# Sends a failure alert to the Discord webhook configured via DISCORD_BACKUP_ALERTS_URL.
notify_discord_failure() {
    local exit_code="$1"
    local line_no="$2"
    local failed_command="$3"

    local webhook_url="${DISCORD_BACKUP_ALERTS_URL:-}"
    if [ -z "${webhook_url}" ]; then
        echo "WARN: DISCORD_BACKUP_ALERTS_URL not set, skipping Discord alert" >&2
        return 0
    fi

    local description
    description="$(printf '**Command:** `%s`\n**Line:** %s\n**Exit code:** %s\n**Host:** `%s`' \
        "${failed_command}" "${line_no}" "${exit_code}" "$(hostname)")"

    local payload
    payload="$(jq -n \
        --arg content "🚨 Outline backup script failed" \
        --arg title "outline_backup.sh exited with code ${exit_code}" \
        --arg description "${description}" \
        --argjson color 16711680 \
        '{content: $content, embeds: [{title: $title, description: $description, color: $color}]}')"

    curl -sS -m 10 -X POST \
        -H "Content-Type: application/json" \
        -d "${payload}" \
        "${webhook_url}" >/dev/null 2>&1 || echo "WARN: failed to send Discord alert" >&2
}

on_error() {
    local exit_code=$?
    notify_discord_failure "${exit_code}" "${LINENO}" "${BASH_COMMAND}"
}
trap on_error ERR

cleanup() {
    [ -d "${WORK_DIR}" ] && sudo rm -rf "${WORK_DIR}" 2>/dev/null || true
    [ -n "${STAGE_DIR}" ] && [ -d "${STAGE_DIR}" ] && sudo rm -rf "${STAGE_DIR}" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "${WORK_DIR}"

# 1. Dump DB
echo "Dumping database..."
docker compose exec -T postgres pg_dump \
    -U "${SQL_USER}" \
    -d "${SQL_DBNAME}" \
    -F c \
    -Z 9 > "${WORK_DIR}/outline_db.dump"

if [ ! -s "${WORK_DIR}/outline_db.dump" ]; then
    echo "ERROR: DB dump is empty (silent failure)" >&2
    exit 1
fi

# 2. Copy volume
echo "Copying volume: ${OUTLINE_VOLUME}"
sudo docker run --rm \
    -v "${OUTLINE_VOLUME}:/volume-data:ro" \
    -v "$(cd "${WORK_DIR}" && pwd):/backup-data" \
    busybox \
    sh -c "cp -a /volume-data/. /backup-data/ 2>/dev/null || true"

# 3. Create archive with db/ and media/ structure expected by restore
echo "Creating archive: ${ARCHIVE_PATH}"
STAGE_DIR="$(mktemp -d)"
mkdir -p "${STAGE_DIR}/db" "${STAGE_DIR}/media"

mv "${WORK_DIR}/outline_db.dump" "${STAGE_DIR}/db/"
sudo cp -rp "${WORK_DIR}/." "${STAGE_DIR}/media/"

mkdir -p "${BACKUP_ROOT}"
sudo tar -czf "${ARCHIVE_PATH}" -C "${STAGE_DIR}" .

echo "Archive created: ${ARCHIVE_PATH}"

# 4. Upload via SFTP
echo "Uploading to SFTP..."
source venv/bin/activate
python sftp_backup.py --archive-path "${ARCHIVE_PATH}"

echo "Backup completed successfully."
