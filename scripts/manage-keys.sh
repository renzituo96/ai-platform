#!/usr/bin/env bash
# Enterprise multi-tenant Virtual API Key management CLI for LiteLLM Proxy.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CRED_FILE="${HOME}/.config/ai-platform/credentials.env"
BASE_URL="${AI_GATEWAY_URL:-http://127.0.0.1}"

load_master_key() {
  if [[ -n "${LITELLM_MASTER_KEY:-}" ]]; then
    return 0
  fi
  if [[ -r "$CRED_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CRED_FILE"
  fi
  if [[ -z "${LITELLM_MASTER_KEY:-}" ]] && ensure_kubeconfig; then
    LITELLM_MASTER_KEY="$(kubectl -n ai-platform get secret ai-platform-secrets -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
  fi
  if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
    log_err "Unable to locate LITELLM_MASTER_KEY."
    exit 1
  fi
}

usage() {
  cat <<USAGE
Usage: bash scripts/manage-keys.sh <command> [options]

Commands:
  create   Generate a new tenant virtual API key
           --alias <name>       Key alias (default: tenant-key)
           --rpm <num>          Requests per minute limit (default: 30)
           --tpm <num>          Tokens per minute limit (default: 60000)
           --budget <usd>       Optional max budget in USD (e.g. 10)
           --models <m1,m2>     Comma-separated allowed models (optional; default: all)
           --duration <dur>     Expiry duration, e.g. 30d, 24h (optional)
  list     List existing virtual keys
  info     Inspect a key: info <api_key>
  revoke   Revoke/delete a key: revoke <api_key>

Environment:
  AI_GATEWAY_URL   Gateway base URL (default: http://127.0.0.1)
USAGE
}

CMD="${1:-}"
[[ -z "$CMD" || "$CMD" == "-h" || "$CMD" == "--help" ]] && { usage; exit 0; }
shift

load_master_key

case "$CMD" in
  create)
    ALIAS="tenant-key"
    RPM="30"
    TPM="60000"
    BUDGET=""
    MODELS=""
    DURATION=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --alias)    ALIAS="$2"; shift 2 ;;
        --rpm)      RPM="$2"; shift 2 ;;
        --tpm)      TPM="$2"; shift 2 ;;
        --budget)   BUDGET="$2"; shift 2 ;;
        --models)   MODELS="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        *) log_err "Unknown flag: $1"; exit 1 ;;
      esac
    done

    PAYLOAD="$(jq -n \
      --arg alias "$ALIAS" \
      --argjson rpm "$RPM" \
      --argjson tpm "$TPM" \
      --arg budget "$BUDGET" \
      --arg models "$MODELS" \
      --arg duration "$DURATION" '
      {key_alias: $alias, rpm_limit: $rpm, tpm_limit: $tpm}
      + (if $budget != "" then {max_budget: ($budget | tonumber)} else {} end)
      + (if $duration != "" then {duration: $duration} else {} end)
      + (if $models != "" then {models: ($models | split(","))} else {} end)
    ')"

    curl -fsS -X POST "${BASE_URL}/key/generate" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
      -H "Content-Type: application/json" \
      -d "$PAYLOAD" | jq .
    ;;

  list)
    curl -fsS "${BASE_URL}/key/list?return_full_object=true" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" | jq .
    ;;

  info)
    KEY="${1:-}"
    [[ -z "$KEY" ]] && { log_err "Usage: manage-keys.sh info <key>"; exit 1; }
    curl -fsS "${BASE_URL}/key/info?key=${KEY}" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" | jq .
    ;;

  revoke)
    KEY="${1:-}"
    [[ -z "$KEY" ]] && { log_err "Usage: manage-keys.sh revoke <key>"; exit 1; }
    curl -fsS -X POST "${BASE_URL}/key/delete" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
      -H "Content-Type: application/json" \
      -d "$(jq -n --arg k "$KEY" '{keys: [$k]}')" | jq .
    ;;

  *)
    log_err "Unknown command: $CMD"
    usage
    exit 1
    ;;
esac
