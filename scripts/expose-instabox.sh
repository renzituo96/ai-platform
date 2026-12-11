#!/usr/bin/env bash
# Expose Traefik HTTP NodePort on Instabox sandboxes via instabox-port for external HTTPS calls.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

if ! is_instabox; then
  log_warn "instabox-port not detected. On standard VPS, ports 80/443 are exposed directly by Traefik."
  exit 0
fi

ensure_kubeconfig || { log_err "KUBECONFIG not found. Deploy cluster first."; exit 1; }

PRIVATE_FLAG=""
if [[ "${1:-}" == "--private" ]]; then
  PRIVATE_FLAG="--private"
fi

TRAEFIK_NODEPORT="$(kubectl -n kube-system get svc traefik -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}' 2>/dev/null || true)"
if [[ -z "$TRAEFIK_NODEPORT" ]]; then
  log_err "Could not detect Traefik web NodePort in kube-system."
  exit 1
fi

log_step "Publishing Traefik Ingress NodePort ${TRAEFIK_NODEPORT} via instabox-port"
# shellcheck disable=SC2086
OUT="$(instabox-port publish "${TRAEFIK_NODEPORT}" ${PRIVATE_FLAG} 2>&1)"
echo "$OUT"

URL="$(printf '%s\n' "$OUT" | grep -Eo 'https://[^[:space:]]+' | head -n 1 || true)"
if [[ -n "$URL" ]]; then
  URL="${URL%/}"
  echo ""
  log_ok "External HTTPS Endpoints Ready:"
  echo "  OpenAI API Base: ${URL}/v1"
  echo "  LiteLLM Admin:   ${URL}/ui"
  echo "  Grafana Monitor: ${URL}/grafana"
fi
