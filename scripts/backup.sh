#!/usr/bin/env bash
# Backup and restore PostgreSQL LiteLLM metadata (virtual keys, teams, budgets, spend logs)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

ensure_kubeconfig || { log_err "KUBECONFIG not found."; exit 1; }

ACTION="${1:-backup}"
BACKUP_DIR="${2:-${HOME}/.local/share/ai-platform/backups}"

case "$ACTION" in
  backup)
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    TS="$(date -u +%Y%m%d-%H%M%S)"
    OUT="${BACKUP_DIR}/litellm-${TS}.sql.gz"
    log_step "Backing up PostgreSQL database 'litellm' -> ${OUT}"
    kubectl -n ai-platform exec statefulset/postgres -- pg_dump -U litellm litellm | gzip -9 > "$OUT"
    chmod 600 "$OUT"
    # Retain latest 7 backups
    # shellcheck disable=SC2012
    ls -1t "${BACKUP_DIR}"/litellm-*.sql.gz 2>/dev/null | tail -n +8 | xargs -r rm -f
    log_ok "Backup saved: ${OUT} ($(du -h "$OUT" | awk '{print $1}'))"
    ;;

  restore)
    FILE="${2:-}"
    if [[ -z "$FILE" || ! -r "$FILE" ]]; then
      log_err "Usage: bash scripts/backup.sh restore <backup.sql.gz>"
      exit 1
    fi
    log_step "Restoring PostgreSQL database 'litellm' from ${FILE}"
    gunzip -c "$FILE" | kubectl -n ai-platform exec -i statefulset/postgres -- psql -U litellm -d litellm
    log_ok "Database restore completed. Restarting LiteLLM..."
    kubectl -n ai-platform rollout restart deployment/litellm
    kubectl -n ai-platform rollout status deployment/litellm --timeout=180s
    ;;

  *)
    log_err "Usage: bash scripts/backup.sh [backup [dir] | restore <file.sql.gz>]"
    exit 1
    ;;
esac
