#!/usr/bin/env bash
# Cleanly uninstall ai-platform workloads (and optionally K3s + persistent data with --purge)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

PURGE=false
if [[ "${1:-}" == "--purge" ]]; then
  PURGE=true
fi

if ensure_kubeconfig && command -v kubectl >/dev/null 2>&1; then
  log_step "Removing Kubernetes namespaces: ai-platform, monitoring"
  kubectl delete namespace ai-platform --ignore-not-found --wait=true || true
  kubectl delete namespace monitoring --ignore-not-found --wait=true || true
  kubectl delete clusterrole ai-platform-prometheus --ignore-not-found || true
  kubectl delete clusterrolebinding ai-platform-prometheus --ignore-not-found || true
  kubectl delete runtimeclass nvidia --ignore-not-found || true
  kubectl -n kube-system delete daemonset nvidia-device-plugin-daemonset dcgm-exporter --ignore-not-found || true
  log_ok "Kubernetes workloads removed."
fi

if [[ "$PURGE" == "true" ]]; then
  log_step "Purging K3s and local credentials"
  if [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
    run_sudo /usr/local/bin/k3s-uninstall.sh || true
  fi
  rm -rf "${HOME}/.config/ai-platform"
  log_ok "Full purge completed."
fi
