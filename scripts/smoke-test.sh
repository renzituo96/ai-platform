#!/usr/bin/env bash
# End-to-end automated acceptance test for ai-platform:
# Health -> Auth Enforcement (401) -> Virtual Key Issuance -> Local Non-Stream & SSE Stream
# -> Cloud Routing (if configured) -> Key Revocation -> Observability & NetworkPolicy Checks

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

BASE_URL="${AI_GATEWAY_URL:-http://127.0.0.1}"
CRED_FILE="${HOME}/.config/ai-platform/credentials.env"

ensure_kubeconfig || { log_err "KUBECONFIG not available."; exit 1; }

if [[ -r "$CRED_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CRED_FILE"
fi
if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
  LITELLM_MASTER_KEY="$(kubectl -n ai-platform get secret ai-platform-secrets -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
fi

PASS=0
FAIL=0
TEMP_KEY=""

cleanup() {
  if [[ -n "$TEMP_KEY" ]]; then
    curl -fsS -X POST "${BASE_URL}/key/delete" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
      -H "Content-Type: application/json" \
      -d "{\"keys\":[\"${TEMP_KEY}\"]}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

assert_ok() {
  local name="$1"
  PASS=$((PASS + 1))
  log_ok "[PASS] ${name}"
}

assert_fail() {
  local name="$1"
  local detail="${2:-}"
  FAIL=$((FAIL + 1))
  log_err "[FAIL] ${name} ${detail}"
}

log_step "Running End-to-End Smoke Tests against ${BASE_URL}"

# 1. Gateway Health Probes
if curl -fsS --max-time 10 "${BASE_URL}/health/liveliness" >/dev/null && \
   curl -fsS --max-time 10 "${BASE_URL}/health/readiness" >/dev/null; then
  assert_ok "Gateway liveliness & readiness probes (HTTP 200)"
else
  assert_fail "Gateway health probes"
fi

# 2. Unauthorized Access Must Be Rejected (401)
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
  -X POST "${BASE_URL}/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{"model":"ai-default","messages":[{"role":"user","content":"hi"}]}')"
if [[ "$HTTP_CODE" == "401" || "$HTTP_CODE" == "403" ]]; then
  assert_ok "Unauthenticated request properly rejected (HTTP ${HTTP_CODE})"
else
  assert_fail "Unauthenticated request rejection" "(got HTTP ${HTTP_CODE}, expected 401)"
fi

# 3. NetworkPolicy Security Check
NP_COUNT="$(kubectl -n ai-platform get networkpolicy --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "$NP_COUNT" -ge 4 ]]; then
  assert_ok "Zero-Trust NetworkPolicies active (${NP_COUNT} policies in ai-platform)"
else
  assert_fail "Zero-Trust NetworkPolicies" "(found ${NP_COUNT}, expected >=4)"
fi

# 4. Generate Ephemeral Multi-Tenant Virtual Key (RPM=30)
KEY_RESP="$(curl -fsS --max-time 15 -X POST "${BASE_URL}/key/generate" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"key_alias":"smoke-test-ephemeral","rpm_limit":30,"tpm_limit":60000}' || true)"
TEMP_KEY="$(printf '%s' "$KEY_RESP" | jq -r '.key // empty' 2>/dev/null || true)"
if [[ -n "$TEMP_KEY" ]]; then
  assert_ok "Multi-tenant Virtual Key issued via PostgreSQL-backed LiteLLM API"
else
  assert_fail "Virtual Key issuance" "(response: ${KEY_RESP})"
  TEMP_KEY="${LITELLM_MASTER_KEY}"
fi

# 5. List Available Models
MODELS_JSON="$(curl -fsS --max-time 15 "${BASE_URL}/v1/models" \
  -H "Authorization: Bearer ${TEMP_KEY}" || true)"
MODEL_IDS="$(printf '%s' "$MODELS_JSON" | jq -r '.data[].id' 2>/dev/null | tr '\n' ' ' || true)"
if printf '%s' "$MODEL_IDS" | grep -q "ai-default"; then
  assert_ok "GET /v1/models succeeded (models: ${MODEL_IDS})"
else
  assert_fail "GET /v1/models" "(response: ${MODELS_JSON})"
fi

# 6. Local Model Non-Streaming Chat Completion
CHAT_RESP="$(curl -fsS --max-time 120 -X POST "${BASE_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${TEMP_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"ai-default","messages":[{"role":"user","content":"Reply with exactly one word: PONG"}],"max_tokens":16,"temperature":0}' || true)"
CHAT_TEXT="$(printf '%s' "$CHAT_RESP" | jq -r '.choices[0].message.content // empty' 2>/dev/null || true)"
if [[ -n "$CHAT_TEXT" ]]; then
  assert_ok "Local inference non-streaming (/v1/chat/completions -> ai-default): '${CHAT_TEXT//$'\n'/ }'"
else
  assert_fail "Local inference non-streaming" "(response: ${CHAT_RESP})"
fi

# 7. Local Model SSE Streaming Chat Completion
STREAM_OUT="$(curl -fsS -N --max-time 120 -X POST "${BASE_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${TEMP_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"ai-default","messages":[{"role":"user","content":"Count 1 2 3"}],"max_tokens":16,"stream":true}' || true)"
if printf '%s' "$STREAM_OUT" | grep -q "data:" && printf '%s' "$STREAM_OUT" | grep -q "\[DONE\]"; then
  assert_ok "Local inference SSE streaming (stream=true returned chunks & [DONE])"
else
  assert_fail "Local inference SSE streaming" "(output truncated)"
fi

# 8. Cloud Model Routing Verification (when cloud-default is configured)
if printf '%s' "$MODEL_IDS" | grep -q "cloud-default"; then
  CLOUD_RESP="$(curl -fsS --max-time 60 -X POST "${BASE_URL}/v1/chat/completions" \
    -H "Authorization: Bearer ${TEMP_KEY}" \
    -H "Content-Type: application/json" \
    -d '{"model":"cloud-default","messages":[{"role":"user","content":"Reply with exactly one word: CLOUD_OK"}],"max_tokens":256,"temperature":0}' || true)"
  CLOUD_TEXT="$(printf '%s' "$CLOUD_RESP" | jq -r '(.choices[0].message.content | select(. != null and . != "")) // .choices[0].message.reasoning_content // .choices[0].message.reasoning // empty' 2>/dev/null | head -c 80 || true)"
  if [[ -n "$CLOUD_TEXT" ]]; then
    assert_ok "Cloud hybrid route (/v1/chat/completions -> cloud-default): '${CLOUD_TEXT//$'\n'/ }'"
  else
    assert_fail "Cloud hybrid route (cloud-default)" "(response: ${CLOUD_RESP})"
  fi
fi

# 9. Prometheus Metrics Security & Authenticated Scrape Check
UNAUTH_METRICS="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${BASE_URL}/metrics/")"
AUTH_METRICS="$(curl -fsSL --max-time 10 -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" "${BASE_URL}/metrics/" 2>/dev/null | grep -m 1 'litellm_' || true)"
if [[ "$UNAUTH_METRICS" == "401" || "$UNAUTH_METRICS" == "403" ]] && [[ -n "$AUTH_METRICS" ]]; then
  assert_ok "LiteLLM /metrics protected (unauth=${UNAUTH_METRICS}) & authenticated metrics active"
else
  assert_fail "LiteLLM Prometheus /metrics" "(unauth=${UNAUTH_METRICS}, sample='${AUTH_METRICS}')"
fi

# 10. Monitoring Stack Check (if deployed)
if kubectl get ns monitoring >/dev/null 2>&1; then
  if curl -fsS --max-time 10 "${BASE_URL}/grafana/api/health" | grep -q '"database"'; then
    assert_ok "Grafana reachable at ${BASE_URL}/grafana/api/health"
  else
    assert_fail "Grafana health check at ${BASE_URL}/grafana/api/health"
  fi
fi

echo ""
log_info "Smoke Test Summary: PASS=${PASS}, FAIL=${FAIL}"
if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
log_ok "All automated smoke tests passed!"
