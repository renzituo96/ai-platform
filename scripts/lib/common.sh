#!/usr/bin/env bash
# Common helper library for ai-platform operational scripts

set -euo pipefail

# Colors (safe when non-interactive)
if [[ -t 1 ]]; then
  C_RESET='\033[0m'
  C_BLUE='\033[1;34m'
  C_GREEN='\033[1;32m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[1;31m'
  C_CYAN='\033[1;36m'
else
  C_RESET='' C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_CYAN=''
fi

log_info() { echo -e "${C_BLUE}[INFO]${C_RESET} $*"; }
log_ok()   { echo -e "${C_GREEN}[ OK ]${C_RESET} $*"; }
log_warn() { echo -e "${C_YELLOW}[WARN]${C_RESET} $*" >&2; }
log_err()  { echo -e "${C_RED}[ERR ]${C_RESET} $*" >&2; }
log_step() { echo -e "\n${C_CYAN}===> $*${C_RESET}"; }

run_sudo() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    log_err "This operation requires root privileges (sudo not found): $*"
    exit 1
  fi
}

ensure_kubeconfig() {
  if [[ -n "${KUBECONFIG:-}" && -r "${KUBECONFIG}" ]]; then
    export KUBECONFIG
    return 0
  fi
  if [[ -r /etc/rancher/k3s/k3s.yaml ]]; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
    return 0
  fi
  if [[ -r "${HOME}/.kube/config" ]]; then
    export KUBECONFIG="${HOME}/.kube/config"
    return 0
  fi
  return 1
}

gen_hex_secret() {
  local bytes="${1:-24}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$bytes"
  else
    od -An -N"$bytes" -tx1 /dev/urandom | tr -d ' \n'
  fi
}

detect_cpu_cores() {
  nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 2
}

detect_total_mem_mb() {
  awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 4096
}

detect_avail_disk_gb() {
  local target="${1:-/}"
  df -BG --output=avail "$target" 2>/dev/null | tail -n 1 | tr -dc '0-9' || echo 10
}

# Outputs: "<gpu_count>|<vram_mb>|<gpu_name>"
detect_gpu_info() {
  if command -v nvidia-smi >/dev/null 2>&1; then
    local out count vram name
    out="$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>/dev/null || true)"
    if [[ -n "$out" ]]; then
      count="$(printf '%s\n' "$out" | grep -c .)"
      name="$(printf '%s\n' "$out" | head -n 1 | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}')"
      vram="$(printf '%s\n' "$out" | head -n 1 | awk -F',' '{gsub(/[^0-9]/, "", $2); print $2}')"
      vram="${vram:-0}"
      echo "${count}|${vram}|${name}"
      return 0
    fi
  fi
  echo "0|0|none"
}

detect_best_data_dir() {
  if [[ -n "${DATA_DIR:-}" ]]; then
    echo "$DATA_DIR"
    return 0
  fi
  if mountpoint -q /data 2>/dev/null; then
    local data_avail root_avail
    data_avail="$(detect_avail_disk_gb /data)"
    root_avail="$(detect_avail_disk_gb /)"
    if [[ "$data_avail" -ge "$root_avail" && "$data_avail" -ge 8 ]]; then
      echo "/data/k3s"
      return 0
    fi
  fi
  echo "/var/lib/rancher/k3s"
}

# Outputs: "<mode>|<profile>|<default_model>"
recommend_hardware_plan() {
  local req_mode="${1:-auto}"
  local req_profile="${2:-auto}"
  local req_model="${3:-}"

  local mem_mb gpu_info gpu_count gpu_vram
  mem_mb="$(detect_total_mem_mb)"
  gpu_info="$(detect_gpu_info)"
  IFS='|' read -r gpu_count gpu_vram _ <<< "$gpu_info"

  local mode="$req_mode"
  if [[ "$mode" == "auto" ]]; then
    if [[ "$gpu_count" -ge 1 ]]; then
      if [[ "$gpu_vram" -ge 15000 ]]; then
        mode="gpu-vllm"
      else
        mode="gpu-ollama"
      fi
    else
      mode="cpu"
    fi
  fi

  local profile="$req_profile"
  if [[ "$profile" == "auto" ]]; then
    if [[ "$mem_mb" -lt 5800 ]]; then
      profile="lite"
    else
      profile="full"
    fi
  fi

  local model="$req_model"
  if [[ -z "$model" ]]; then
    case "$mode" in
      cpu)
        if [[ "$mem_mb" -lt 5800 ]]; then
          model="qwen2.5:0.5b"
        elif [[ "$mem_mb" -lt 15000 ]]; then
          model="qwen2.5:1.5b"
        else
          model="qwen2.5:7b"
        fi
        ;;
      gpu-ollama)
        if [[ "$gpu_vram" -lt 7500 ]]; then
          model="qwen2.5:3b"
        else
          model="qwen2.5:7b"
        fi
        ;;
      gpu-vllm)
        model="Qwen/Qwen2.5-7B-Instruct"
        ;;
      *)
        model="qwen2.5:1.5b"
        ;;
    esac
  fi

  echo "${mode}|${profile}|${model}"
}

detect_public_ip() {
  curl -fsS --max-time 4 https://ifconfig.me 2>/dev/null \
    || curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null \
    || hostname -I 2>/dev/null | awk '{print $1}' \
    || echo "127.0.0.1"
}

is_instabox() {
  [[ -x /usr/local/bin/instabox-port ]]
}
