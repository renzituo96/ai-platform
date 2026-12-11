#!/usr/bin/env bash
# Configure external OpenAI-compatible cloud models & automatic local->cloud fallback in LiteLLM.
# Secrets are stored ONLY in Kubernetes Secret `cloud-provider-secrets` (never committed to Git).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CLOUD_BASE_URL=""
CLOUD_API_KEY=""
CLOUD_MODELS=""
CLOUD_ALIAS="cloud-default"
ENABLE_FALLBACK="true"
FALLBACK_TARGET=""
LOCAL_MODEL=""
LOCAL_BACKEND=""

usage() {
  cat <<USAGE
Usage: bash scripts/configure-cloud.sh [options]

Options:
  --base-url <url>          OpenAI-compatible API base URL (e.g. https://api.openai.com/v1)
  --api-key <key>           API key for the cloud upstream
  --model <m1[,m2,...]>     Upstream model ID(s), comma-separated (first becomes '${CLOUD_ALIAS}')
  --alias <name>            Primary cloud alias exposed to callers (default: cloud-default)
  --enable-fallback <bool>  Fallback ai-default -> cloud-default on local error/timeout (default: true)
  --local-model <model>     Override local model name (auto-detected from inference-config if omitted)
  --local-backend <mode>    Override local backend: cpu|gpu-ollama|gpu-vllm (auto-detected if omitted)
  -h, --help                Show help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-url)        CLOUD_BASE_URL="$2"; shift 2 ;;
    --api-key)         CLOUD_API_KEY="$2"; shift 2 ;;
    --model)           CLOUD_MODELS="$2"; shift 2 ;;
    --alias)           CLOUD_ALIAS="$2"; shift 2 ;;
    --enable-fallback) ENABLE_FALLBACK="$2"; shift 2 ;;
    --local-model)     LOCAL_MODEL="$2"; shift 2 ;;
    --local-backend)   LOCAL_BACKEND="$2"; shift 2 ;;
    -h|--help)         usage; exit 0 ;;
    *) log_err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

ensure_kubeconfig || { log_err "KUBECONFIG not found. Deploy cluster first."; exit 1; }

if [[ -z "$CLOUD_BASE_URL" || -z "$CLOUD_API_KEY" || -z "$CLOUD_MODELS" ]]; then
  log_err "--base-url, --api-key, and --model are required."
  usage
  exit 1
fi

# Strip trailing slash from base URL
CLOUD_BASE_URL="${CLOUD_BASE_URL%/}"

# Auto-detect local backend and model from inference-config ConfigMap
if [[ -z "$LOCAL_BACKEND" ]]; then
  LOCAL_BACKEND="$(kubectl -n ai-platform get cm inference-config -o jsonpath='{.data.INFERENCE_MODE}' 2>/dev/null || echo "cpu")"
fi
if [[ -z "$LOCAL_MODEL" ]]; then
  LOCAL_MODEL="$(kubectl -n ai-platform get cm inference-config -o jsonpath='{.data.DEFAULT_MODEL}' 2>/dev/null || echo "qwen2.5:1.5b")"
fi

log_step "Updating Kubernetes Secret: cloud-provider-secrets"
kubectl -n ai-platform create secret generic cloud-provider-secrets \
  --from-literal=CLOUD_API_BASE="${CLOUD_BASE_URL}" \
  --from-literal=CLOUD_API_KEY="${CLOUD_API_KEY}" \
  --dry-run=client -o yaml | kubectl apply -f -

log_step "Generating hybrid LiteLLM routing config (local=${LOCAL_BACKEND}/${LOCAL_MODEL}, cloud=${CLOUD_MODELS})"

TMP_CFG="$(mktemp)"
trap 'rm -f "$TMP_CFG"' EXIT

if [[ "$LOCAL_BACKEND" == "gpu-vllm" ]]; then
  LOCAL_LITELLM_MODEL="hosted_vllm/local-llm"
  LOCAL_API_BASE="http://vllm.ai-platform.svc.cluster.local:8000/v1"
  LOCAL_EXTRA_KEY="      api_key: dummy"
else
  LOCAL_LITELLM_MODEL="ollama_chat/${LOCAL_MODEL}"
  LOCAL_API_BASE="http://ollama.ai-platform.svc.cluster.local:11434"
  LOCAL_EXTRA_KEY=""
fi

IFS=',' read -r -a MODEL_ARR <<< "$CLOUD_MODELS"
PRIMARY_CLOUD_MODEL="$(echo "${MODEL_ARR[0]}" | xargs)"
FALLBACK_TARGET="${CLOUD_ALIAS}"

{
  cat <<YAML_HEAD
model_list:
  # Primary unified alias (local-first; falls back to ${FALLBACK_TARGET} if enabled)
  - model_name: ai-default
    litellm_params:
      model: ${LOCAL_LITELLM_MODEL}
      api_base: ${LOCAL_API_BASE}
${LOCAL_EXTRA_KEY}
      timeout: 120

  # Explicit local model route
  - model_name: local-llm
    litellm_params:
      model: ${LOCAL_LITELLM_MODEL}
      api_base: ${LOCAL_API_BASE}
${LOCAL_EXTRA_KEY}
      timeout: 120

  # Primary cloud alias
  - model_name: ${CLOUD_ALIAS}
    litellm_params:
      model: openai/${PRIMARY_CLOUD_MODEL}
      api_base: os.environ/CLOUD_API_BASE
      api_key: os.environ/CLOUD_API_KEY
      timeout: 120
YAML_HEAD

  # Register each explicit cloud model ID directly for hybrid multi-model callers
  for raw_m in "${MODEL_ARR[@]}"; do
    m="$(echo "$raw_m" | xargs)"
    [[ -z "$m" ]] && continue
    cat <<YAML_M
  - model_name: ${m}
    litellm_params:
      model: openai/${m}
      api_base: os.environ/CLOUD_API_BASE
      api_key: os.environ/CLOUD_API_KEY
      timeout: 120
YAML_M
  done

  cat <<YAML_MID

litellm_settings:
  drop_params: true
  set_verbose: false
  num_retries: 2
  request_timeout: 120
  callbacks: ["prometheus"]
  cache: true
  cache_params:
    type: redis
    host: redis.ai-platform.svc.cluster.local
    port: 6379
    password: os.environ/REDIS_PASSWORD

router_settings:
  routing_strategy: simple-shuffle
  redis_host: redis.ai-platform.svc.cluster.local
  redis_port: 6379
  redis_password: os.environ/REDIS_PASSWORD
  allowed_fails: 2
  cooldown_time: 30
YAML_MID

  if [[ "$ENABLE_FALLBACK" == "true" ]]; then
    cat <<YAML_FB
  fallbacks:
    - {"ai-default": ["${FALLBACK_TARGET}"]}
YAML_FB
  fi

  cat <<YAML_TAIL

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
  database_url: os.environ/DATABASE_URL
  store_model_in_db: true
  allow_requests_on_db_unavailable: true
  ui_access_mode: admin_only
YAML_TAIL
} > "$TMP_CFG"

# Strip empty lines created if LOCAL_EXTRA_KEY was blank inside litellm_params
sed -i '/^$/N;/^\n$/D' "$TMP_CFG"

kubectl -n ai-platform create configmap litellm-config \
  --from-file=config.yaml="$TMP_CFG" \
  --dry-run=client -o yaml | kubectl apply -f -

log_step "Rolling out LiteLLM Proxy with updated hybrid routing"
kubectl -n ai-platform rollout restart deployment/litellm
kubectl -n ai-platform rollout status deployment/litellm --timeout=240s

log_ok "Cloud upstream configured: alias='${CLOUD_ALIAS}' -> '${PRIMARY_CLOUD_MODEL}' (fallback=${ENABLE_FALLBACK})"
