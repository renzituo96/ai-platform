#!/usr/bin/env bash
# ==============================================================================
# ai-platform — Enterprise Kubernetes AI Gateway & Inference One-Command Installer
# Works seamlessly on any Linux VPS (CPU or NVIDIA GPU) and Instabox sandboxes.
#
# Quick start:
#   curl -fsSL https://raw.githubusercontent.com/<OWNER>/ai-platform/main/scripts/install.sh | bash
# ==============================================================================

set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"

DEFAULT_REPO="${AI_PLATFORM_REPO:-YOUR_GITHUB_USER/ai-platform}"
DEFAULT_REF="${AI_PLATFORM_REF:-main}"

# Defaults (override via CLI flags or env vars)
REQ_MODE="${AI_MODE:-auto}"             # auto | cpu | gpu-ollama | gpu-vllm
REQ_PROFILE="${AI_PROFILE:-auto}"       # auto | lite | full
REQ_MODEL="${AI_MODEL:-}"
DATA_DIR="${DATA_DIR:-}"
DOMAIN="${AI_DOMAIN:-}"
TLS_EMAIL="${AI_EMAIL:-}"
CLOUD_BASE_URL="${CLOUD_BASE_URL:-}"
CLOUD_API_KEY="${CLOUD_API_KEY:-}"
CLOUD_MODEL="${CLOUD_MODEL:-}"
CLOUD_FALLBACK="${CLOUD_FALLBACK:-true}"
SKIP_K3S="${SKIP_K3S:-false}"
SKIP_SMOKE_TEST="${SKIP_SMOKE_TEST:-false}"

usage() {
  cat <<USAGE
Enterprise K8s AI Platform Installer (CPU / NVIDIA GPU Auto-Adaptive)

Usage:
  bash scripts/install.sh [options]
  curl -fsSL https://raw.githubusercontent.com/${DEFAULT_REPO}/main/scripts/install.sh | bash -s -- [options]

Options:
  --mode <mode>             auto | cpu | gpu-ollama | gpu-vllm (default: auto)
  --profile <profile>       auto | lite | full (full includes Prometheus + Grafana; default: auto)
  --model <model>           Override default local model (e.g. qwen2.5:1.5b, Qwen/Qwen2.5-7B-Instruct)
  --data-dir <path>         K3s data & PVC storage root (auto-detects /data if present)
  --domain <fqdn>           Bind public domain name on Ingress (for standard VPS)
  --email <email>           Enable Let's Encrypt HTTPS via cert-manager (requires --domain)
  --cloud-base-url <url>    Optional external OpenAI-compatible API base URL
  --cloud-api-key <key>     Optional external cloud API key (stored only in K8s Secret)
  --cloud-model <m1[,m2]>   Optional external cloud model ID(s), comma-separated
  --cloud-fallback <bool>   Auto-fallback local -> cloud on error/timeout (default: true)
  --skip-k3s                Deploy into an existing Kubernetes cluster instead of installing K3s
  --skip-smoke-test         Skip post-install end-to-end smoke tests
  -h, --help                Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)            REQ_MODE="$2"; shift 2 ;;
    --profile)         REQ_PROFILE="$2"; shift 2 ;;
    --model)           REQ_MODEL="$2"; shift 2 ;;
    --data-dir)        DATA_DIR="$2"; shift 2 ;;
    --domain)          DOMAIN="$2"; shift 2 ;;
    --email)           TLS_EMAIL="$2"; shift 2 ;;
    --cloud-base-url)  CLOUD_BASE_URL="$2"; shift 2 ;;
    --cloud-api-key)   CLOUD_API_KEY="$2"; shift 2 ;;
    --cloud-model)     CLOUD_MODEL="$2"; shift 2 ;;
    --cloud-fallback)  CLOUD_FALLBACK="$2"; shift 2 ;;
    --skip-k3s)        SKIP_K3S="true"; shift ;;
    --skip-smoke-test) SKIP_SMOKE_TEST="true"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "[ERR ] Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# ------------------------------------------------------------------------------
# 1. Resolve repository directory (supports local execution AND curl | bash)
# ------------------------------------------------------------------------------
resolve_repo_dir() {
  local script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "$script_path" && -f "$script_path" ]]; then
    local candidate
    candidate="$(cd "$(dirname "$script_path")/.." && pwd)"
    if [[ -f "${candidate}/k8s/base/kustomization.yaml" ]]; then
      echo "$candidate"
      return 0
    fi
  fi

  local target_dir="${INSTALL_DIR:-}"
  if [[ -z "$target_dir" ]]; then
    if [[ -d /data/workspace && -w /data/workspace ]]; then
      target_dir="/data/workspace/ai-platform"
    else
      target_dir="${HOME}/ai-platform"
    fi
  fi

  if ! command -v git >/dev/null 2>&1; then
    echo "[INFO] Installing git to fetch ai-platform manifests..." >&2
    if command -v apt-get >/dev/null 2>&1; then
      sudo apt-get update -qq && sudo apt-get install -y -qq git curl
    elif command -v dnf >/dev/null 2>&1; then
      sudo dnf install -y -q git curl
    elif command -v yum >/dev/null 2>&1; then
      sudo yum install -y -q git curl
    fi
  fi

  if [[ -d "${target_dir}/.git" ]]; then
    echo "[INFO] Updating existing repository in ${target_dir}..." >&2
    git -C "$target_dir" pull --ff-only >/dev/null 2>&1 || true
  else
    echo "[INFO] Cloning https://github.com/${DEFAULT_REPO}.git (${DEFAULT_REF}) -> ${target_dir}..." >&2
    git clone --depth 1 --branch "${DEFAULT_REF}" "https://github.com/${DEFAULT_REPO}.git" "$target_dir"
  fi
  echo "$target_dir"
}

REPO_DIR="$(resolve_repo_dir)"
# shellcheck source=lib/common.sh
source "${REPO_DIR}/scripts/lib/common.sh"

# ------------------------------------------------------------------------------
# 2. Preflight & Base Dependency Checks
# ------------------------------------------------------------------------------
ensure_host_deps() {
  local missing=()
  for bin in curl openssl jq; do
    command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    log_info "Installing missing host tools: ${missing[*]}"
    if command -v apt-get >/dev/null 2>&1; then
      run_sudo apt-get update -qq
      run_sudo apt-get install -y -qq "${missing[@]}" ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
      run_sudo dnf install -y -q "${missing[@]}" ca-certificates
    elif command -v yum >/dev/null 2>&1; then
      run_sudo yum install -y -q "${missing[@]}" ca-certificates
    else
      log_err "Unsupported package manager. Please install: ${missing[*]}"
      exit 1
    fi
  fi
}

log_step "Step 1/7: Host Preflight & Hardware Auto-Detection"
[[ "$(uname -s)" == "Linux" ]] || { log_err "This installer supports Linux hosts only."; exit 1; }
ensure_host_deps

CPU_CORES="$(detect_cpu_cores)"
MEM_MB="$(detect_total_mem_mb)"
GPU_INFO="$(detect_gpu_info)"
IFS='|' read -r GPU_COUNT GPU_VRAM GPU_NAME <<< "$GPU_INFO"

PLAN="$(recommend_hardware_plan "$REQ_MODE" "$REQ_PROFILE" "$REQ_MODEL")"
IFS='|' read -r MODE PROFILE MODEL <<< "$PLAN"
DATA_DIR="$(detect_best_data_dir)"

case "$MODE" in
  cpu|gpu-ollama|gpu-vllm) ;;
  *) log_err "Invalid mode '${MODE}'. Must be one of: auto, cpu, gpu-ollama, gpu-vllm"; exit 1 ;;
esac

AVAIL_GB="$(detect_avail_disk_gb "$(dirname "$DATA_DIR")")"
if [[ "$AVAIL_GB" -lt 6 ]]; then
  log_warn "Available disk at $(dirname "$DATA_DIR") is ${AVAIL_GB} GiB (< 6 GiB recommended)."
fi

log_ok "Detected Host: ${CPU_CORES} vCPU | ${MEM_MB} MiB RAM | GPU: ${GPU_COUNT}x ${GPU_NAME} (${GPU_VRAM} MiB VRAM)"
log_ok "Resolved Plan: mode=${MODE} | profile=${PROFILE} | model=${MODEL} | data_dir=${DATA_DIR}"

# ------------------------------------------------------------------------------
# 3. GPU Runtime Setup (NVIDIA Container Toolkit) when GPU mode is selected
# ------------------------------------------------------------------------------
setup_nvidia_runtime() {
  if [[ "$GPU_COUNT" -lt 1 ]]; then
    log_err "GPU mode '${MODE}' requested, but nvidia-smi did not detect an NVIDIA GPU."
    log_err "Install NVIDIA host drivers first, or re-run with '--mode cpu'."
    exit 1
  fi

  if command -v nvidia-container-runtime >/dev/null 2>&1; then
    log_ok "NVIDIA Container Runtime already installed."
    return 0
  fi

  log_step "Installing NVIDIA Container Toolkit for Kubernetes GPU scheduling"
  if command -v apt-get >/dev/null 2>&1; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
      run_sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
      sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
      run_sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
    run_sudo apt-get update -qq
    run_sudo apt-get install -y -qq nvidia-container-toolkit
  elif command -v dnf >/dev/null 2>&1; then
    curl -s -L https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo | \
      run_sudo tee /etc/yum.repos.d/nvidia-container-toolkit.repo >/dev/null
    run_sudo dnf install -y -q nvidia-container-toolkit
  else
    log_err "Please install nvidia-container-toolkit manually for your distro, then re-run."
    exit 1
  fi
  log_ok "NVIDIA Container Toolkit installed."
}

if [[ "$MODE" == gpu-* ]]; then
  setup_nvidia_runtime
fi

# ------------------------------------------------------------------------------
# 4. Install or Reuse Kubernetes (K3s)
# ------------------------------------------------------------------------------
log_step "Step 2/7: Bootstrapping Kubernetes (K3s)"
if [[ "$SKIP_K3S" == "true" ]]; then
  ensure_kubeconfig || { log_err "--skip-k3s set but no valid KUBECONFIG found."; exit 1; }
  log_ok "Using existing Kubernetes cluster: $(kubectl config current-context 2>/dev/null || echo default)"
else
  if ensure_kubeconfig && command -v kubectl >/dev/null 2>&1 && kubectl get nodes >/dev/null 2>&1; then
    log_ok "Kubernetes cluster already running — reusing existing installation."
    if [[ "$MODE" == gpu-* ]] && run_sudo systemctl is-active --quiet k3s 2>/dev/null; then
      log_info "Ensuring K3s containerd detects NVIDIA runtime..."
      run_sudo systemctl restart k3s
    fi
  else
    if ss -tln 2>/dev/null | grep -qE '[:.]80\s'; then
      log_warn "Port 80 appears to be in use on host. Traefik Ingress may fail to bind port 80 unless freed."
    fi
    run_sudo mkdir -p "${DATA_DIR}" "${DATA_DIR}/storage" "${DATA_DIR}/agent/etc/containerd/config-v3.toml.d"
    cat <<'EOF_CTR_OPT' | run_sudo tee "${DATA_DIR}/agent/etc/containerd/config-v3.toml.d/10-discard-blobs.toml" >/dev/null
version = 3

[plugins.'io.containerd.cri.v1.images']
  discard_unpacked_layers = true
EOF_CTR_OPT
    log_info "Installing K3s (data-dir=${DATA_DIR})..."
    curl -sfL https://get.k3s.io | \
      run_sudo env INSTALL_K3S_EXEC="server --write-kubeconfig-mode 644 --data-dir ${DATA_DIR} --default-local-storage-path ${DATA_DIR}/storage" sh -
    ensure_kubeconfig
  fi

  log_info "Waiting for K3s node and Traefik Ingress Controller to become Ready..."
  for _ in $(seq 1 60); do
    if kubectl get nodes 2>/dev/null | grep -q " Ready "; then
      break
    fi
    sleep 3
  done
  kubectl wait --for=condition=Ready nodes --all --timeout=120s
  # Wait for Traefik deployment created by K3s HelmChart
  for _ in $(seq 1 60); do
    if kubectl -n kube-system get deploy traefik >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done
  kubectl -n kube-system rollout status deployment/traefik --timeout=180s
  log_ok "K3s cluster and Traefik Ingress are Ready."
fi

# ------------------------------------------------------------------------------
# 5. Idempotent Enterprise Secrets Provisioning
# ------------------------------------------------------------------------------
log_step "Step 3/7: Provisioning Kubernetes Secrets (Zero Hardcoded Credentials)"
CRED_DIR="${HOME}/.config/ai-platform"
CRED_FILE="${CRED_DIR}/credentials.env"
mkdir -p "$CRED_DIR"
chmod 700 "$CRED_DIR"

kubectl apply -f "${REPO_DIR}/k8s/base/namespace.yaml"
if [[ "$PROFILE" == "full" ]]; then
  kubectl apply -f "${REPO_DIR}/k8s/monitoring/namespace.yaml"
fi

if kubectl -n ai-platform get secret ai-platform-secrets >/dev/null 2>&1; then
  log_ok "Existing secret 'ai-platform-secrets' found — preserving credentials."
  LITELLM_MASTER_KEY="$(kubectl -n ai-platform get secret ai-platform-secrets -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
  UI_PASSWORD="$(kubectl -n ai-platform get secret ai-platform-secrets -o jsonpath='{.data.UI_PASSWORD}' | base64 -d)"
else
  LITELLM_MASTER_KEY="sk-ai-$(gen_hex_secret 20)"
  LITELLM_SALT_KEY="sk-salt-$(gen_hex_secret 20)"
  UI_PASSWORD="$(gen_hex_secret 12)"
  POSTGRES_PASSWORD="$(gen_hex_secret 16)"
  REDIS_PASSWORD="$(gen_hex_secret 16)"
  DATABASE_URL="postgresql://litellm:${POSTGRES_PASSWORD}@postgres.ai-platform.svc.cluster.local:5432/litellm"

  kubectl -n ai-platform create secret generic ai-platform-secrets \
    --from-literal=LITELLM_MASTER_KEY="${LITELLM_MASTER_KEY}" \
    --from-literal=LITELLM_SALT_KEY="${LITELLM_SALT_KEY}" \
    --from-literal=UI_PASSWORD="${UI_PASSWORD}" \
    --from-literal=POSTGRES_PASSWORD="${POSTGRES_PASSWORD}" \
    --from-literal=REDIS_PASSWORD="${REDIS_PASSWORD}" \
    --from-literal=DATABASE_URL="${DATABASE_URL}"
  log_ok "Generated and stored fresh Kubernetes Secret 'ai-platform-secrets'."
fi

GRAFANA_ADMIN_PASSWORD=""
if [[ "$PROFILE" == "full" ]]; then
  if kubectl -n monitoring get secret monitoring-secrets >/dev/null 2>&1; then
    GRAFANA_ADMIN_PASSWORD="$(kubectl -n monitoring get secret monitoring-secrets -o jsonpath='{.data.GRAFANA_ADMIN_PASSWORD}' | base64 -d)"
  else
    GRAFANA_ADMIN_PASSWORD="$(gen_hex_secret 12)"
  fi
  kubectl -n monitoring create secret generic monitoring-secrets \
    --from-literal=GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD}" \
    --from-literal=LITELLM_METRICS_TOKEN="${LITELLM_MASTER_KEY}" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

# Persist operator credentials locally (0600, outside git repo)
cat <<EOF_CREDS > "$CRED_FILE"
# Generated by ai-platform installer — DO NOT COMMIT
LITELLM_MASTER_KEY='${LITELLM_MASTER_KEY}'
UI_USERNAME='admin'
UI_PASSWORD='${UI_PASSWORD}'
GRAFANA_ADMIN_USER='admin'
GRAFANA_ADMIN_PASSWORD='${GRAFANA_ADMIN_PASSWORD}'
AI_PLATFORM_MODE='${MODE}'
AI_PLATFORM_MODEL='${MODEL}'
EOF_CREDS
chmod 600 "$CRED_FILE"

# ------------------------------------------------------------------------------
# 6. Deploy AI Platform Overlay + Dynamic Model & Cloud Config
# ------------------------------------------------------------------------------
log_step "Step 4/7: Deploying AI Platform (overlay=${MODE}, model=${MODEL})"

# Delete previous immutable model-loader Job if re-running
kubectl -n ai-platform delete job ollama-model-loader --ignore-not-found >/dev/null 2>&1 || true

# Apply Kustomize overlay cleanly
kubectl apply -k "${REPO_DIR}/k8s/overlays/${MODE}"

# Ensure inference-config reflects exact resolved MODEL (supports --model override cleanly)
kubectl -n ai-platform create configmap inference-config \
  --from-literal=INFERENCE_MODE="${MODE}" \
  --from-literal=DEFAULT_MODEL="${MODEL}" \
  --dry-run=client -o yaml | kubectl apply -f -

# If Ollama overlay, restart model-loader job so it reads the updated inference-config
if [[ "$MODE" == "cpu" || "$MODE" == "gpu-ollama" ]]; then
  kubectl -n ai-platform delete job ollama-model-loader --ignore-not-found >/dev/null 2>&1 || true
  kubectl apply -f "${REPO_DIR}/k8s/overlays/${MODE}/model-loader-job.yaml"
fi

# Generate exact LiteLLM config (local-only or hybrid local + cloud fallback)
if [[ -n "$CLOUD_BASE_URL" && -n "$CLOUD_API_KEY" && -n "$CLOUD_MODEL" ]]; then
  bash "${REPO_DIR}/scripts/configure-cloud.sh" \
    --base-url "$CLOUD_BASE_URL" \
    --api-key "$CLOUD_API_KEY" \
    --model "$CLOUD_MODEL" \
    --enable-fallback "$CLOUD_FALLBACK" \
    --local-model "$MODEL" \
    --local-backend "$MODE"
else
  TMP_LOCAL_CFG="$(mktemp)"
  if [[ "$MODE" == "gpu-vllm" ]]; then
    LOCAL_SPEC="hosted_vllm/local-llm"
    LOCAL_URL="http://vllm.ai-platform.svc.cluster.local:8000/v1"
    EXTRA_API_KEY="      api_key: dummy"
  else
    LOCAL_SPEC="ollama_chat/${MODEL}"
    LOCAL_URL="http://ollama.ai-platform.svc.cluster.local:11434"
    EXTRA_API_KEY=""
  fi
  cat <<EOF_LOCAL_CFG > "$TMP_LOCAL_CFG"
model_list:
  - model_name: ai-default
    litellm_params:
      model: ${LOCAL_SPEC}
      api_base: ${LOCAL_URL}
${EXTRA_API_KEY}
      timeout: 120
  - model_name: local-llm
    litellm_params:
      model: ${LOCAL_SPEC}
      api_base: ${LOCAL_URL}
${EXTRA_API_KEY}
      timeout: 120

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

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
  database_url: os.environ/DATABASE_URL
  store_model_in_db: true
  allow_requests_on_db_unavailable: true
  ui_access_mode: admin_only
EOF_LOCAL_CFG
  sed -i '/^$/N;/^\n$/D' "$TMP_LOCAL_CFG"
  kubectl -n ai-platform create configmap litellm-config \
    --from-file=config.yaml="$TMP_LOCAL_CFG" \
    --dry-run=client -o yaml | kubectl apply -f -
  rm -f "$TMP_LOCAL_CFG"
fi

# ------------------------------------------------------------------------------
# 7. Deploy Monitoring Stack (when profile == full)
# ------------------------------------------------------------------------------
if [[ "$PROFILE" == "full" ]]; then
  log_step "Step 5/7: Deploying Observability Stack (Prometheus + Grafana)"
  kubectl apply -k "${REPO_DIR}/k8s/monitoring"
else
  log_step "Step 5/7: Skipping Monitoring Stack (profile=lite)"
fi

# ------------------------------------------------------------------------------
# 8. Optional Domain & Let's Encrypt HTTPS (for standard VPS)
# ------------------------------------------------------------------------------
if [[ -n "$DOMAIN" ]]; then
  log_step "Configuring Ingress Domain: ${DOMAIN}"
  kubectl -n ai-platform patch ingress ai-gateway-ingress --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/spec/rules/0/host\",\"value\":\"${DOMAIN}\"}]"
  if [[ "$PROFILE" == "full" ]]; then
    kubectl -n monitoring patch ingress grafana-ingress --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/rules/0/host\",\"value\":\"${DOMAIN}\"}]"
  fi

  if [[ -n "$TLS_EMAIL" ]]; then
    log_info "Installing cert-manager for automated Let's Encrypt TLS..."
    kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.16.2/cert-manager.yaml
    kubectl -n cert-manager rollout status deployment/cert-manager-webhook --timeout=180s
    sed "s/ops@example.com/${TLS_EMAIL}/g" "${REPO_DIR}/k8s/tls/letsencrypt-issuer.yaml" | kubectl apply -f -
    kubectl -n ai-platform annotate ingress ai-gateway-ingress cert-manager.io/cluster-issuer=letsencrypt-prod --overwrite
    kubectl -n ai-platform patch ingress ai-gateway-ingress --type=merge \
      -p "{\"spec\":{\"tls\":[{\"hosts\":[\"${DOMAIN}\"],\"secretName\":\"ai-gateway-tls\"}]}}"
    if [[ "$PROFILE" == "full" ]]; then
      kubectl -n monitoring annotate ingress grafana-ingress cert-manager.io/cluster-issuer=letsencrypt-prod --overwrite
      kubectl -n monitoring patch ingress grafana-ingress --type=merge \
        -p "{\"spec\":{\"tls\":[{\"hosts\":[\"${DOMAIN}\"],\"secretName\":\"grafana-tls\"}]}}"
    fi
    log_ok "Let's Encrypt TLS configured for https://${DOMAIN}"
  fi
fi

# ------------------------------------------------------------------------------
# 9. Wait for Workloads & Model Preload
# ------------------------------------------------------------------------------
log_step "Step 6/7: Waiting for Core Workloads & Model Readiness"
kubectl -n ai-platform rollout status statefulset/postgres --timeout=180s
kubectl -n ai-platform rollout status deployment/redis --timeout=120s

if [[ "$MODE" == "gpu-vllm" ]]; then
  log_info "Waiting for vLLM GPU server (downloading model weights may take several minutes)..."
  kubectl -n ai-platform rollout status deployment/vllm --timeout=900s
else
  kubectl -n ai-platform rollout status deployment/ollama --timeout=300s
  log_info "Waiting for Ollama model loader job to pull '${MODEL}' (first pull may take 1-5 min)..."
  kubectl -n ai-platform wait --for=condition=complete job/ollama-model-loader --timeout=600s
fi

kubectl -n ai-platform rollout restart deployment/litellm >/dev/null 2>&1 || true
kubectl -n ai-platform rollout status deployment/litellm --timeout=300s

if [[ "$PROFILE" == "full" ]]; then
  kubectl -n monitoring rollout status deployment/prometheus --timeout=180s
  kubectl -n monitoring rollout status deployment/grafana --timeout=180s
fi

# ------------------------------------------------------------------------------
# 10. Post-Install Automated Smoke Tests & Access Summary
# ------------------------------------------------------------------------------
log_step "Step 7/7: Verification & Connection Summary"
if [[ "$SKIP_SMOKE_TEST" != "true" ]]; then
  bash "${REPO_DIR}/scripts/smoke-test.sh"
fi

if [[ -n "$DOMAIN" ]]; then
  SCHEME="http"
  [[ -n "$TLS_EMAIL" ]] && SCHEME="https"
  ACCESS_URL="${SCHEME}://${DOMAIN}"
else
  PUB_IP="$(detect_public_ip)"
  ACCESS_URL="http://${PUB_IP}"
fi

echo ""
echo "=============================================================================="
log_ok "ai-platform Deployment Completed Successfully!"
echo "=============================================================================="
echo "  Mode / Model   : ${MODE} / ${MODEL} (profile=${PROFILE})"
echo "  OpenAI API URL : ${ACCESS_URL}/v1"
echo "  LiteLLM UI     : ${ACCESS_URL}/ui  (user: admin)"
if [[ "$PROFILE" == "full" ]]; then
  echo "  Grafana UI     : ${ACCESS_URL}/grafana  (user: admin)"
fi
echo "  Credentials    : ${CRED_FILE} (chmod 600)"
echo ""
echo "  Quick Test (local):"
echo "    source ${CRED_FILE}"
echo "    curl -s http://127.0.0.1/v1/chat/completions \\"
echo "      -H \"Authorization: Bearer \${LITELLM_MASTER_KEY}\" \\"
echo "      -H \"Content-Type: application/json\" \\"
echo "      -d '{\"model\":\"ai-default\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello!\"}]}'"
if is_instabox; then
  echo ""
  log_info "Instabox sandbox detected: run 'bash ${REPO_DIR}/scripts/expose-instabox.sh' to get a public HTTPS URL."
fi
echo "=============================================================================="
