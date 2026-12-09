#!/usr/bin/env bash
# Restores and verifies a Desk Remote backup produced by scripts/backup-db.sh.
# Usage:
#   TARGET_DATABASE_URL=postgres://... ./scripts/restore-db.sh /path/to/desk-cn-20261208T000000Z.dump[.age|.enc]
#   DESK_HEADSCALE_RESTORE_DIR=/var/lib/headscale ./scripts/restore-db.sh /path/to/desk-headscale-cn-*.tar.gz[.age|.enc]
# Decryption: *.age needs DESK_BACKUP_AGE_IDENTITY=<age identity file>; *.enc (deprecated openssl format) needs
# DESK_BACKUP_PASSPHRASE.
set -euo pipefail

ARCHIVE_PATH="${1:-}"
TARGET_DB_URL="${TARGET_DATABASE_URL:-${DATABASE_URL:-${DESK_DATABASE_URL:-}}}"

if [[ -z "${ARCHIVE_PATH}" || ! -f "${ARCHIVE_PATH}" ]]; then
  echo "Usage: TARGET_DATABASE_URL=postgres://... $0 <backup.dump|backup.dump.age|backup.dump.enc>" >&2
  echo "       DESK_HEADSCALE_RESTORE_DIR=<dir> $0 <desk-headscale-*.tar.gz[.age|.enc]>" >&2
  exit 1
fi

ARCHIVE_DIR="$(cd "$(dirname "${ARCHIVE_PATH}")" && pwd)"
ARCHIVE_FILE="$(basename "${ARCHIVE_PATH}")"

if [[ -f "${ARCHIVE_PATH}.sha256" ]]; then
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "${ARCHIVE_DIR}" && sha256sum -c "${ARCHIVE_FILE}.sha256" >/dev/null)
  else
    (cd "${ARCHIVE_DIR}" && shasum -a 256 -c "${ARCHIVE_FILE}.sha256" >/dev/null)
  fi
fi

WORK_TMP=""
cleanup() {
  if [[ -n "${WORK_TMP}" && -f "${WORK_TMP}" ]]; then
    rm -f "${WORK_TMP}"
  fi
}
trap cleanup EXIT

DUMP_INPUT="${ARCHIVE_PATH}"
PLAIN_NAME="${ARCHIVE_FILE}"
if [[ "${ARCHIVE_FILE}" == *.age ]]; then
  if [[ -z "${DESK_BACKUP_AGE_IDENTITY:-}" || ! -f "${DESK_BACKUP_AGE_IDENTITY}" ]]; then
    echo "ERROR: DESK_BACKUP_AGE_IDENTITY must point to the age identity file to decrypt ${ARCHIVE_FILE}." >&2
    exit 1
  fi
  WORK_TMP="$(mktemp)"
  age -d -i "${DESK_BACKUP_AGE_IDENTITY}" -o "${WORK_TMP}" "${ARCHIVE_PATH}"
  DUMP_INPUT="${WORK_TMP}"
  PLAIN_NAME="${ARCHIVE_FILE%.age}"
elif [[ "${ARCHIVE_FILE}" == *.enc ]]; then
  if [[ -z "${DESK_BACKUP_PASSPHRASE:-}" ]]; then
    echo "ERROR: DESK_BACKUP_PASSPHRASE is required to decrypt ${ARCHIVE_FILE}." >&2
    exit 1
  fi
  echo "WARNING: the openssl *.enc backup format is deprecated; switch backups to DESK_BACKUP_AGE_RECIPIENT." >&2
  WORK_TMP="$(mktemp)"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
    -in "${ARCHIVE_PATH}" -out "${WORK_TMP}" -pass env:DESK_BACKUP_PASSPHRASE
  DUMP_INPUT="${WORK_TMP}"
  PLAIN_NAME="${ARCHIVE_FILE%.enc}"
fi

if [[ "${PLAIN_NAME}" == *.tar.gz ]]; then
  # Headscale archive: db.sqlite + noise_private.key. Stop Headscale (scale to 0) before restoring into its volume.
  RESTORE_DIR="${DESK_HEADSCALE_RESTORE_DIR:-}"
  if [[ -z "${RESTORE_DIR}" ]]; then
    echo "ERROR: DESK_HEADSCALE_RESTORE_DIR is required to restore ${ARCHIVE_FILE}." >&2
    exit 1
  fi
  mkdir -p "${RESTORE_DIR}"
  rm -f "${RESTORE_DIR}/db.sqlite-wal" "${RESTORE_DIR}/db.sqlite-shm"
  tar -C "${RESTORE_DIR}" -xzf "${DUMP_INPUT}"
  if command -v sqlite3 >/dev/null 2>&1; then
    echo "headscale_integrity=$(sqlite3 "${RESTORE_DIR}/db.sqlite" 'PRAGMA integrity_check;')"
  fi
  echo "headscale_restored=${RESTORE_DIR}"
  exit 0
fi

if [[ -z "${TARGET_DB_URL}" ]]; then
  echo "ERROR: TARGET_DATABASE_URL or DATABASE_URL is required." >&2
  exit 1
fi

SERVER_MAJOR="$(psql "${TARGET_DB_URL}" -Atqc "SHOW server_version_num;" | cut -c1-2)"
LOCAL_MAJOR="$(pg_restore --version 2>/dev/null | grep -Eo '[0-9]+' | head -n1 || echo 0)"

if (( LOCAL_MAJOR >= SERVER_MAJOR )); then
  pg_restore \
    --dbname="${TARGET_DB_URL}" \
    --clean \
    --if-exists \
    --no-owner \
    --no-privileges \
    --single-transaction \
    "${DUMP_INPUT}"
elif command -v docker >/dev/null 2>&1; then
  docker run --rm -i --network host "postgres:${SERVER_MAJOR}-alpine" \
    pg_restore \
    --dbname="${TARGET_DB_URL}" \
    --clean \
    --if-exists \
    --no-owner \
    --no-privileges \
    --single-transaction < "${DUMP_INPUT}"
else
  echo "ERROR: pg_restore ${SERVER_MAJOR}+ is required (found ${LOCAL_MAJOR})." >&2
  exit 1
fi

psql "${TARGET_DB_URL}" -v ON_ERROR_STOP=1 -Atqc \
  "SELECT 'migrations=' || COUNT(*) FROM schema_migrations; SELECT 'organizations=' || COUNT(*) FROM organizations;"
