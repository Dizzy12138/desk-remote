#!/usr/bin/env bash
# Creates a consistent PostgreSQL custom-format backup with SHA-256 verification, optional AES-256 encryption,
# local retention pruning, and optional S3-compatible off-site upload (COS / OSS / MinIO / AWS S3 / Cloudflare R2).
set -euo pipefail

DB_URL="${DATABASE_URL:-${DESK_DATABASE_URL:-}}"
if [[ -z "${DB_URL}" ]]; then
  echo "ERROR: DATABASE_URL (or DESK_DATABASE_URL) is required." >&2
  exit 1
fi

BACKUP_DIR="${DESK_BACKUP_DIR:-/var/backups/desk-remote}"
REGION_TAG="${DESK_REGION:-default}"
RETENTION_DAYS="${DESK_BACKUP_RETENTION_DAYS:-14}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BASENAME="desk-${REGION_TAG}-${TIMESTAMP}.dump"

mkdir -p "${BACKUP_DIR}"
RAW_PATH="${BACKUP_DIR}/${BASENAME}"

SERVER_MAJOR="$(psql "${DB_URL}" -Atqc "SHOW server_version_num;" | cut -c1-2)"
LOCAL_MAJOR="$(pg_dump --version 2>/dev/null | grep -Eo '[0-9]+' | head -n1 || echo 0)"

if (( LOCAL_MAJOR >= SERVER_MAJOR )); then
  pg_dump --dbname="${DB_URL}" --format=custom --compress=6 --no-owner --no-privileges --file="${RAW_PATH}"
elif command -v docker >/dev/null 2>&1; then
  docker run --rm --network host "postgres:${SERVER_MAJOR}-alpine" \
    pg_dump --dbname="${DB_URL}" --format=custom --compress=6 --no-owner --no-privileges > "${RAW_PATH}"
else
  echo "ERROR: pg_dump ${SERVER_MAJOR}+ is required (found ${LOCAL_MAJOR})." >&2
  exit 1
fi

FINAL_PATH="${RAW_PATH}"
if [[ -n "${DESK_BACKUP_PASSPHRASE:-}" ]]; then
  ENC_PATH="${RAW_PATH}.enc"
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
    -in "${RAW_PATH}" -out "${ENC_PATH}" -pass env:DESK_BACKUP_PASSPHRASE
  rm -f "${RAW_PATH}"
  FINAL_PATH="${ENC_PATH}"
fi

if command -v sha256sum >/dev/null 2>&1; then
  (cd "${BACKUP_DIR}" && sha256sum "$(basename "${FINAL_PATH}")" > "$(basename "${FINAL_PATH}").sha256")
else
  (cd "${BACKUP_DIR}" && shasum -a 256 "$(basename "${FINAL_PATH}")" > "$(basename "${FINAL_PATH}").sha256")
fi

if [[ -n "${DESK_BACKUP_S3_URI:-}" ]]; then
  S3_ARGS=()
  if [[ -n "${DESK_BACKUP_S3_ENDPOINT:-}" ]]; then
    S3_ARGS+=(--endpoint-url "${DESK_BACKUP_S3_ENDPOINT}")
  fi
  DEST_PREFIX="${DESK_BACKUP_S3_URI%/}"
  aws "${S3_ARGS[@]}" s3 cp "${FINAL_PATH}" "${DEST_PREFIX}/$(basename "${FINAL_PATH}")" --only-show-errors
  aws "${S3_ARGS[@]}" s3 cp "${FINAL_PATH}.sha256" "${DEST_PREFIX}/$(basename "${FINAL_PATH}").sha256" --only-show-errors
fi

if [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]] && (( RETENTION_DAYS > 0 )); then
  find "${BACKUP_DIR}" -maxdepth 1 -type f -name "desk-${REGION_TAG}-*.dump*" -mtime +"${RETENTION_DAYS}" -delete || true
fi

echo "${FINAL_PATH}"
