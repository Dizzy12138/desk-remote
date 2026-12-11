#!/usr/bin/env bash
# Creates a consistent backup with SHA-256 verification, encryption, local retention pruning, and optional
# S3-compatible off-site upload (COS / OSS / MinIO / AWS S3 / Cloudflare R2).
#
# Targets (DESK_BACKUP_TARGET):
#   postgres  (default) PostgreSQL custom-format dump of DATABASE_URL.
#   headscale           Online SQLite `.backup` of ${DESK_HEADSCALE_DIR:-/var/lib/headscale}/db.sqlite plus
#                       noise_private.key, packed as a tar.gz (run on the node that mounts the Headscale PVC).
#
# Encryption (in order of preference):
#   DESK_BACKUP_AGE_RECIPIENT   age public key(s) (space/comma separated) -> *.age; restore with
#                               DESK_BACKUP_AGE_IDENTITY=<identity file>. The private key never lives in-cluster.
#   DESK_BACKUP_PASSPHRASE      DEPRECATED openssl AES-256-CBC + PBKDF2 (200k iterations) -> *.enc.
# Uploading to DESK_BACKUP_S3_URI is refused unless one of the above is configured.
set -euo pipefail

TARGET="${DESK_BACKUP_TARGET:-postgres}"
BACKUP_DIR="${DESK_BACKUP_DIR:-/var/backups/desk-remote}"
REGION_TAG="${DESK_REGION:-default}"
RETENTION_DAYS="${DESK_BACKUP_RETENTION_DAYS:-14}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
AGE_RECIPIENTS="${DESK_BACKUP_AGE_RECIPIENT:-}"

case "${TARGET}" in
  postgres)
    PREFIX="desk-${REGION_TAG}-"
    BASENAME="${PREFIX}${TIMESTAMP}.dump"
    ;;
  headscale)
    PREFIX="desk-headscale-${REGION_TAG}-"
    BASENAME="${PREFIX}${TIMESTAMP}.tar.gz"
    ;;
  *)
    echo "ERROR: unsupported DESK_BACKUP_TARGET=${TARGET} (expected postgres or headscale)." >&2
    exit 1
    ;;
esac

if [[ -n "${DESK_BACKUP_S3_URI:-}" && -z "${AGE_RECIPIENTS}" && -z "${DESK_BACKUP_PASSPHRASE:-}" ]]; then
  echo "ERROR: refusing to upload an unencrypted backup to ${DESK_BACKUP_S3_URI}; set DESK_BACKUP_AGE_RECIPIENT (preferred) or DESK_BACKUP_PASSPHRASE." >&2
  exit 1
fi

umask 077
mkdir -p "${BACKUP_DIR}"
RAW_PATH="${BACKUP_DIR}/${BASENAME}"
ENC_PATH=""
STAGE_DIR=""
COMPLETED=0

# On any failure, never leave a truncated dump or an unencrypted plaintext copy behind on the backup volume
# (retention only prunes by age, so a failed run would otherwise keep plaintext data for RETENTION_DAYS).
cleanup() {
  if [[ -n "${STAGE_DIR}" ]]; then
    rm -rf "${STAGE_DIR}"
  fi
  if [[ "${COMPLETED}" -ne 1 ]]; then
    rm -f "${RAW_PATH}"
    if [[ -n "${ENC_PATH}" ]]; then
      rm -f "${ENC_PATH}" "${ENC_PATH}.sha256"
    fi
  fi
}
trap cleanup EXIT

backup_postgres() {
  local db_url="${DATABASE_URL:-${DESK_DATABASE_URL:-}}"
  if [[ -z "${db_url}" ]]; then
    echo "ERROR: DATABASE_URL (or DESK_DATABASE_URL) is required." >&2
    exit 1
  fi
  local server_major local_major
  server_major="$(psql "${db_url}" -Atqc "SHOW server_version_num;" | cut -c1-2)"
  local_major="$(pg_dump --version 2>/dev/null | grep -Eo '[0-9]+' | head -n1 || echo 0)"

  if (( local_major >= server_major )); then
    pg_dump --dbname="${db_url}" --format=custom --compress=6 --no-owner --no-privileges --file="${RAW_PATH}"
  elif command -v docker >/dev/null 2>&1; then
    docker run --rm --network host "postgres:${server_major}-alpine" \
      pg_dump --dbname="${db_url}" --format=custom --compress=6 --no-owner --no-privileges > "${RAW_PATH}"
  else
    echo "ERROR: pg_dump ${server_major}+ is required (found ${local_major})." >&2
    exit 1
  fi
}

backup_headscale() {
  local hs_dir="${DESK_HEADSCALE_DIR:-/var/lib/headscale}"
  if [[ ! -f "${hs_dir}/db.sqlite" ]]; then
    echo "ERROR: ${hs_dir}/db.sqlite not found." >&2
    exit 1
  fi
  local stage
  stage="$(mktemp -d "${BACKUP_DIR}/.headscale-stage.XXXXXX")"
  STAGE_DIR="${stage}"
  # sqlite3 .backup takes a consistent online snapshot even while Headscale writes (WAL mode).
  sqlite3 "${hs_dir}/db.sqlite" ".timeout 10000" ".backup '${stage}/db.sqlite'"
  if [[ -f "${hs_dir}/noise_private.key" ]]; then
    cp -p "${hs_dir}/noise_private.key" "${stage}/noise_private.key"
  else
    echo "WARNING: ${hs_dir}/noise_private.key not found; archive contains the database only." >&2
  fi
  local members=(db.sqlite)
  [[ -f "${stage}/noise_private.key" ]] && members+=(noise_private.key)
  tar -C "${stage}" -czf "${RAW_PATH}" "${members[@]}"
}

"backup_${TARGET}"

FINAL_PATH="${RAW_PATH}"
if [[ -n "${AGE_RECIPIENTS}" ]]; then
  AGE_ARGS=()
  for recipient in ${AGE_RECIPIENTS//,/ }; do
    AGE_ARGS+=(-r "${recipient}")
  done
  ENC_PATH="${RAW_PATH}.age"
  age "${AGE_ARGS[@]}" -o "${ENC_PATH}" "${RAW_PATH}"
  rm -f "${RAW_PATH}"
  FINAL_PATH="${ENC_PATH}"
elif [[ -n "${DESK_BACKUP_PASSPHRASE:-}" ]]; then
  echo "WARNING: DESK_BACKUP_PASSPHRASE (openssl AES-256-CBC, unauthenticated) is deprecated; set DESK_BACKUP_AGE_RECIPIENT to switch to age public-key encryption." >&2
  ENC_PATH="${RAW_PATH}.enc"
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
    -in "${RAW_PATH}" -out "${ENC_PATH}" -pass env:DESK_BACKUP_PASSPHRASE
  rm -f "${RAW_PATH}"
  FINAL_PATH="${ENC_PATH}"
else
  echo "WARNING: backup is stored UNENCRYPTED at ${RAW_PATH} (local only)." >&2
fi

if command -v sha256sum >/dev/null 2>&1; then
  (cd "${BACKUP_DIR}" && sha256sum "$(basename "${FINAL_PATH}")" > "$(basename "${FINAL_PATH}").sha256")
else
  (cd "${BACKUP_DIR}" && shasum -a 256 "$(basename "${FINAL_PATH}")" > "$(basename "${FINAL_PATH}").sha256")
fi

# The local (encrypted) backup is complete; an upload failure below still fails the job but keeps it.
COMPLETED=1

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
  find "${BACKUP_DIR}" -maxdepth 1 -type f -name "${PREFIX}*" -mtime +"${RETENTION_DAYS}" -delete || true
fi

echo "${FINAL_PATH}"
